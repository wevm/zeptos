/-
A call never waits forever on a cell, no result reaches two calls and no ended cell is lost, for
every number of cells and calls. The exec calls past the limit start in the order they came.
`Cells.tla` model-checks the laws with 3 cells and 6 calls. This file proves them with no bound, in
core Lean with no library.

`step` is `step` of `src/core/cells.zig`, rule for rule, with a function from slot numbers in
place of the array of 8 slots. `tests/labs/cells_model_lab.zig` compares it with the Zig code.
-/

structure Slot where
  id : Nat := 0
  ended : Bool := false
  observer : Option Nat := none
  busy : Bool := false
  timer : Bool := false
  holding : Bool := false
  nested : Nat := 0
  settled : Nat := 0
  deriving DecidableEq

structure State where
  limit : Nat
  next : Nat := 1
  slots : Nat → Slot := fun _ => {}

inductive Event where
  | exec (call : Nat)
  | next (call : Nat)
  | thaw (id : Nat)
  | report (slot : Nat) (ended : Bool) (calls : Nat) (output : Bool)
  | settled (slot : Nat)
  | fired (slot : Nat) (quiet : Bool)
  | wait (call id : Nat) (terminate : Bool)
  | «end»

inductive Result where
  | none | yielded | ended | terminated | not_found | observed | full | queued
  deriving DecidableEq, Repr

inductive Timer where
  | none | yield | quiet | cancel
  deriving DecidableEq, Repr

structure Plan where
  slot : Nat := 0
  start : Bool := false
  resolve : Bool := false
  timer : Timer := .none
  stop : Bool := false
  abandon : Bool := false
  result : Result := .none
  call : Option Nat := none
  free : Bool := false
  dropped : List Nat := []

def put (s : State) (i : Nat) (x : Slot) : State :=
  { s with slots := fun j => if j = i then x else s.slots j }

/-- The first of the turn's slots that `p` holds for. -/
def first (s : State) (p : Slot → Bool) : Option Nat :=
  (List.range s.limit).find? fun i => p (s.slots i)

def freeSlot (s : State) : Option Nat := first s fun x => x.id == 0

/-- Whether some live cell has an observer. -/
def observed (s : State) : Bool := (first s fun x => x.id != 0 && x.observer.isSome).isSome

/-- `call` starts the next cell in slot `at` and observes it. -/
def startIn (s : State) (i call : Nat) : State × Plan :=
  ({ put s i { id := s.next, observer := some call, busy := true, timer := true } with
      next := s.next + 1 },
    { slot := i, start := true, timer := .yield })

/-- The running status goes to the observer, and the cell runs on without one. -/
def yieldTo (x : Slot) (p : Plan) : Slot × Plan :=
  ({ x with observer := none, holding := false },
    { p with result := .yielded, call := x.observer })

/-- A held observer takes the running status as soon as something is reported. -/
def yieldHeld (x : Slot) (p : Plan) : Slot × Plan :=
  if x.holding then yieldTo { x with timer := false } { p with timer := .cancel } else (x, p)

def step (s : State) (e : Event) : State × Plan :=
  match e with
  | .exec call =>
    match freeSlot s with
    | some i => startIn s i call
    | none =>
      if observed s then (s, { result := .queued, call := some call })
      else (s, { result := .full, call := some call })
  | .next call =>
    match freeSlot s with
    | some i => startIn s i call
    | none => if observed s then (s, {}) else (s, { result := .full, call := some call })
  | .thaw id =>
    match freeSlot s with
    | some i =>
      ({ put s i { id, busy := true } with next := max s.next (id + 1) },
        { slot := i, start := true })
    | none => (s, { result := .full })
  | .report i ended calls output =>
    let x := s.slots i
    if ended then
      let timer := if x.timer then .cancel else .none
      let p : Plan := { slot := i, abandon := decide (0 < x.nested), timer }
      if x.observer.isSome then
        (put s i {}, { p with result := .ended, call := x.observer, free := true })
      else (put s i { id := x.id, ended := true }, p)
    else
      let x := { x with busy := false, nested := x.nested + calls }
      let (x, p) : Slot × Plan :=
        if 0 < x.settled then
          ({ x with settled := x.settled - 1, busy := true }, { slot := i, resolve := true })
        else (x, { slot := i })
      let (x, p) := if output then yieldHeld x p else (x, p)
      (put s i x, p)
  | .settled i =>
    let x := { s.slots i with nested := (s.slots i).nested - 1 }
    let (x, p) : Slot × Plan :=
      if x.busy then ({ x with settled := x.settled + 1 }, { slot := i })
      else ({ x with busy := true }, { slot := i, resolve := true })
    let (x, p) := yieldHeld x p
    (put s i x, p)
  | .fired i quiet =>
    let x := s.slots i
    if quiet && !x.holding then
      (put s i { x with holding := true, timer := true }, { slot := i, timer := .quiet })
    else
      let (x, p) := yieldTo { x with timer := false } { slot := i }
      (put s i x, p)
  | .wait call id terminate =>
    match first s fun x => x.id != 0 && x.id == id with
    | none => (s, { result := .not_found, call := some call })
    | some i =>
      let x := s.slots i
      if x.observer.isSome then (s, { slot := i, result := .observed, call := some call })
      else if x.ended then
        (put s i {}, { slot := i, result := .ended, call := some call, free := true })
      else if terminate then
        (put s i {},
          { slot := i, stop := true, abandon := decide (0 < x.nested), result := .terminated,
            call := some call, free := true })
      else
        (put s i { x with observer := some call, timer := true, holding := false },
          { slot := i, timer := .yield })
  | .end =>
    ({ s with slots := fun _ => {} },
      { dropped := (List.range s.limit).filter fun i => (s.slots i).id != 0 })

/-! ## The executable model

`lean --run Cells.lean CASES` reads one case per line: the limit, then the events. It prints the
plan and the state after each event, and `tests/labs/cells_model_lab.zig` compares them with the
Zig core's. -/

def flag (t : String) : Option Bool :=
  match t with
  | "0" => some false
  | "1" => some true
  | _ => none

def parseEvent (t : String) : Option Event := do
  let rest := (t.drop 1).toString.splitOn ","
  match (t.take 1).toString, rest with
  | "x", [call] => return .exec (← call.toNat?)
  | "n", [call] => return .next (← call.toNat?)
  | "t", [id] => return .thaw (← id.toNat?)
  | "r", [slot, ended, calls, output] =>
    return .report (← slot.toNat?) (← flag ended) (← calls.toNat?) (← flag output)
  | "s", [slot] => return .settled (← slot.toNat?)
  | "f", [slot, quiet] => return .fired (← slot.toNat?) (← flag quiet)
  | "w", [call, id, stop] => return .wait (← call.toNat?) (← id.toNat?) (← flag stop)
  | "e", [""] => return .end
  | _, _ => none

def bit (b : Bool) : String := if b then "1" else "0"

def orDash (call : Option Nat) : String := (call.map toString).getD "-"

def name (r : String) : String := (r.splitOn ".").getLast!

def renderSlot (x : Slot) : String :=
  s!"{x.id},{bit x.ended},{orDash x.observer},{bit x.busy},{bit x.timer},{bit x.holding}," ++
    s!"{x.nested},{x.settled}"

def render (s : State) (p : Plan) : String :=
  let flags := String.join ([p.start, p.resolve, p.stop, p.abandon, p.free].map bit)
  let dropped := String.intercalate "," (p.dropped.map toString)
  let slots := (List.range s.limit).map fun i => renderSlot (s.slots i)
  s!"{p.slot}|{flags}|{name (reprStr p.timer)}|{name (reprStr p.result)}|{orDash p.call}|" ++
    s!"{dropped}|{s.next}|{String.intercalate "/" slots}"

/-- The slots as a list, so a long run reads each one in constant steps. -/
def flat (s : State) : State :=
  let slots := (List.range s.limit).map s.slots
  { s with slots := fun i => slots.getD i {} }

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some limit := (tokens[0]?).bind String.toNat? | return "bad limit"
  let mut s : State := { limit }
  let mut out := ""
  for token in tokens.drop 1 do
    let some event := parseEvent token | return s!"bad event {token}"
    let (next, plan) := step s event
    s := flat next
    out := out ++ render s plan ++ " "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Cells.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)

/-! # Proofs

The invariant that every reachable state keeps comes first. -/

/-- C6, C9 and half of C10 for one slot. -/
structure Sound (x : Slot) : Prop where
  empty : x.id = 0 → x = {}
  /-- C6: an ended cell has no operation, nested call, timer or observer. -/
  quiet : x.ended = true → x = { id := x.id, ended := true }
  /-- C9: a settled nested call waits only behind an operation in flight. -/
  pumped : 0 < x.settled → x.busy = true
  /-- C10: a timer runs for each observer, and for nothing else. -/
  timed : x.timer = x.observer.isSome
  held : x.holding = true → x.timer = true

structure Good (s : State) : Prop where
  sound : ∀ i, Sound (s.slots i)
  /-- C8: no cell lives past the limit. -/
  bounded : ∀ i, s.limit ≤ i → s.slots i = {}
  one : ∀ i j, (s.slots i).id ≠ 0 → (s.slots i).id = (s.slots j).id → i = j
  fresh : ∀ i, (s.slots i).id < s.next
  /-- C1: a call observes one cell. -/
  calls : ∀ i j c, (s.slots i).observer = some c → (s.slots j).observer = some c → i = j

/-- What the engine promises of an event, which `step` asserts: a call observes nothing yet, a
thawed cell is not live, and an answer names a cell that waits for it. -/
def Valid (s : State) : Event → Prop
  | .exec call | .next call | .wait call _ _ => ∀ i, (s.slots i).observer ≠ some call
  | .thaw id => id ≠ 0 ∧ ∀ i, (s.slots i).id ≠ id
  | .report i _ _ _ => (s.slots i).busy = true
  | .settled i => 0 < (s.slots i).nested
  | .fired i _ => (s.slots i).timer = true
  | .end => True

theorem first_some {s : State} {p : Slot → Bool} {i : Nat} (h : first s p = some i) :
    i < s.limit ∧ p (s.slots i) = true := by
  have a := List.mem_of_find?_eq_some h
  have b := List.find?_some h
  exact ⟨by simpa using a, b⟩

theorem first_none {s : State} {p : Slot → Bool} (h : first s p = none) (i : Nat)
    (inside : i < s.limit) : p (s.slots i) = false := by
  have := (List.find?_eq_none.mp h) i (by simpa using inside)
  simpa using this

/-- Writing a sound slot keeps the invariant when its id and its observer are new or as before. -/
theorem put_good {s : State} (good : Good s) {i : Nat} {x : Slot} {n : Nat} (sound : Sound x)
    (inside : i < s.limit ∨ x = {}) (more : s.next ≤ n) (small : x.id < n)
    (id : x.id = 0 ∨ x.id = (s.slots i).id ∨ ∀ j, (s.slots j).id ≠ x.id)
    (call : ∀ c, x.observer = some c → (s.slots i).observer = some c ∨
      ∀ j, (s.slots j).observer ≠ some c) :
    Good { put s i x with next := n } := by
  constructor
  · intro j
    simp only [put]
    split
    · exact sound
    · exact good.sound j
  · intro j out
    simp only [put] at out ⊢
    split
    · rcases inside with h | h
      · omega
      · exact h
    · exact good.bounded j out
  · intro a b live same
    by_cases ha : a = i <;> by_cases hb : b = i <;>
      simp only [put, ha, hb, ite_true, ite_false] at live same ⊢
    · rcases id with h | h | h
      · exact absurd h live
      · exact good.one i b (by rw [← h]; exact live) (by rw [← h]; exact same)
      · exact absurd same.symm (h b)
    · rcases id with h | h | h
      · exact absurd (same.trans h) live
      · exact ha (good.one a i live (same.trans h))
      · exact absurd same (h a)
    · exact good.one a b live same
  · intro j
    simp only [put]
    split
    · exact small
    · have := good.fresh j
      omega
  · intro a b c left right
    simp only [put] at left right
    split at left <;> split at right <;> rename_i ha hb
    · omega
    · rcases call c left with h | h
      · have := good.calls i b c h right
        omega
      · exact absurd right (h b)
    · rcases call c right with h | h
      · have := good.calls a i c left h
        omega
      · exact absurd left (h a)
    · exact good.calls a b c left right

theorem put_same {s : State} (good : Good s) {i : Nat} {x : Slot} (sound : Sound x)
    (id : x.id = (s.slots i).id) (live : (s.slots i).id ≠ 0)
    (call : ∀ c, x.observer = some c → (s.slots i).observer = some c ∨
      ∀ j, (s.slots j).observer ≠ some c) : Good (put s i x) := by
  have inside : i < s.limit := by
    rcases Nat.lt_or_ge i s.limit with h | h
    · exact h
    · exact absurd (by rw [good.bounded i h]) live
  exact put_good good (n := s.next) sound (.inl inside) (Nat.le_refl _)
    (by rw [id]; exact good.fresh i) (.inr (.inl id)) call

theorem sound_empty : Sound {} := by constructor <;> simp

theorem put_empty {s : State} (good : Good s) (i : Nat) : Good (put s i {}) := by
  refine put_good good (n := s.next) sound_empty (.inr rfl) (Nat.le_refl _) ?_ (.inl rfl) (by simp)
  have := good.fresh i
  simp only
  omega

theorem start_good {s : State} (good : Good s) {i call : Nat} (inside : i < s.limit)
    (new : ∀ j, (s.slots j).observer ≠ some call) : Good (startIn s i call).1 := by
  refine put_good good (.mk ?_ ?_ ?_ ?_ ?_) (.inl inside) (Nat.le_succ _) (Nat.lt_succ_self _)
    (.inr (.inr ?_)) ?_
  · intro zero
    have := good.fresh i
    simp only at zero
    omega
  all_goals simp
  · intro j
    have := good.fresh j
    omega
  · exact .inr new

theorem yieldHeld_same (x : Slot) (p : Plan) :
    (yieldHeld x p).1 = x ∨
      (yieldHeld x p).1 = { x with timer := false, observer := none, holding := false } := by
  unfold yieldHeld yieldTo
  split <;> simp

/-- An early yield keeps a slot sound. -/
theorem yield_sound {x : Slot} (sound : Sound x) (live : x.id ≠ 0) (runs : x.ended = false) :
    Sound { x with timer := false, observer := none, holding := false } := by
  constructor
  · intro h; exact absurd h live
  · intro h; simp [runs] at h
  · exact sound.pumped
  all_goals simp

theorem live_of {x : Slot} (sound : Sound x) (h : x ≠ {}) : x.id ≠ 0 :=
  fun zero => h (sound.empty zero)

theorem runs_of_busy {x : Slot} (sound : Sound x) (h : x.busy = true) :
    x.id ≠ 0 ∧ x.ended = false := by
  constructor
  · intro zero; rw [sound.empty zero] at h; simp at h
  · cases e : x.ended with
    | false => rfl
    | true => rw [sound.quiet e] at h; simp at h

theorem runs_of_nested {x : Slot} (sound : Sound x) (h : 0 < x.nested) :
    x.id ≠ 0 ∧ x.ended = false := by
  constructor
  · intro zero; rw [sound.empty zero] at h; simp at h
  · cases e : x.ended with
    | false => rfl
    | true => rw [sound.quiet e] at h; simp at h

theorem runs_of_timer {x : Slot} (sound : Sound x) (h : x.timer = true) :
    x.id ≠ 0 ∧ x.ended = false := by
  constructor
  · intro zero; rw [sound.empty zero] at h; simp at h
  · cases e : x.ended with
    | false => rfl
    | true => rw [sound.quiet e] at h; simp at h

/-- A slot with the cell, the observer, the timer and the hold of a sound one, that still runs. -/
theorem sound_with {x y : Slot} (sound : Sound x) (live : x.id ≠ 0)
    (id : y.id = x.id) (ended : y.ended = false) (pumped : 0 < y.settled → y.busy = true)
    (observer : y.observer = x.observer) (timer : y.timer = x.timer)
    (holding : y.holding = x.holding) : Sound y := by
  constructor
  · intro h; exact absurd (id ▸ h) live
  · intro h; simp [ended] at h
  · exact pumped
  · rw [timer, observer]; exact sound.timed
  · rw [holding, timer]; exact sound.held

/-- What a slot holds after an answer or a nested call's end, before a held observer yields. -/
theorem put_held {s : State} (good : Good s) {i : Nat} {y : Slot} (p : Plan)
    (live : (s.slots i).id ≠ 0) (sound : Sound y) (id : y.id = (s.slots i).id)
    (runs : y.ended = false) (observer : y.observer = (s.slots i).observer) :
    Good (put s i (yieldHeld y p).1) := by
  rcases yieldHeld_same y p with h | h <;> rw [h]
  · exact put_same good sound id live (by intro c h; exact .inl (observer ▸ h))
  · exact put_same good (yield_sound sound (id ▸ live) runs) id live (by simp)

/-- C1, C2, C6, C8, C9 and the timers of C10 hold in every reachable state. -/
theorem step_good {s : State} (good : Good s) (e : Event) (valid : Valid s e) :
    Good (step s e).1 := by
  cases e with
  | exec call =>
    simp only [step]
    split
    · rename_i i h; exact start_good good (first_some h).1 valid
    · split <;> exact good
  | next call =>
    simp only [step]
    split
    · rename_i i h; exact start_good good (first_some h).1 valid
    · split <;> exact good
  | thaw id =>
    simp only [step]
    split
    · rename_i i h
      have inside := (first_some h).1
      refine put_good good (.mk ?_ ?_ ?_ ?_ ?_) (.inl inside) (Nat.le_max_left _ _) ?_
        (.inr (.inr valid.2)) (by simp)
      · intro zero; exact absurd zero valid.1
      all_goals simp
      omega
    · exact good
  | report i ended calls output =>
    obtain ⟨live, runs⟩ := runs_of_busy (good.sound i) valid
    simp only [step]
    split
    · split
      · exact put_empty good i
      · refine put_same good (.mk ?_ ?_ ?_ ?_ ?_) rfl live (by simp)
        · intro zero; exact absurd zero live
        all_goals simp
    · have pump : ∀ (p : Slot × Plan), p = (if 0 < (s.slots i).settled then
          ({ s.slots i with
              busy := true, nested := (s.slots i).nested + calls,
              settled := (s.slots i).settled - 1 }, { slot := i, resolve := true })
        else ({ s.slots i with busy := false, nested := (s.slots i).nested + calls },
          { slot := i })) → Sound p.1 ∧ p.1.id = (s.slots i).id ∧ p.1.ended = false ∧
            p.1.observer = (s.slots i).observer := by
        intro p h
        subst h
        split
        · exact ⟨sound_with (good.sound i) live rfl runs (by simp) rfl rfl rfl, rfl, runs, rfl⟩
        · refine ⟨sound_with (good.sound i) live rfl runs ?_ rfl rfl rfl, rfl, runs, rfl⟩
          intro h; simp only at h; omega
      obtain ⟨sound, id, on, observer⟩ := pump _ rfl
      split
      · exact put_held good _ live sound id on observer
      · exact put_same good sound id live (by intro c h; exact .inl (observer ▸ h))
  | settled i =>
    obtain ⟨live, runs⟩ := runs_of_nested (good.sound i) valid
    simp only [step]
    split
    · rename_i busy
      exact put_held good _ live
        (sound_with (good.sound i) live rfl runs (fun _ => busy) rfl rfl rfl) rfl runs rfl
    · exact put_held good _ live
        (sound_with (good.sound i) live rfl runs (fun _ => rfl) rfl rfl rfl) rfl runs rfl
  | fired i quiet =>
    obtain ⟨live, runs⟩ := runs_of_timer (good.sound i) valid
    simp only [step]
    split
    · refine put_same good (.mk ?_ ?_ ?_ ?_ ?_) rfl live (by intro c h; exact .inl h)
      · intro zero; exact absurd zero live
      · intro h; simp [runs] at h
      · exact (good.sound i).pumped
      · have := (good.sound i).timed; simp only at *; rw [← this, valid]
      · simp
    · exact put_same good
        (x := { s.slots i with timer := false, observer := none, holding := false })
        (yield_sound (good.sound i) live runs) rfl live (by simp)
  | wait call id terminate =>
    simp only [step]
    split
    · exact good
    · rename_i i h
      have found := (first_some h).2
      have live : (s.slots i).id ≠ 0 := by simp at found; exact found.1
      split
      · exact good
      · split
        · exact put_empty good i
        · rename_i runs
          split
          · exact put_empty good i
          · refine put_same good (.mk ?_ ?_ ?_ ?_ ?_) rfl live ?_
            · intro zero; exact absurd zero live
            · intro h; exact absurd h runs
            · exact (good.sound i).pumped
            · simp
            · simp
            · intro c h; simp only [Option.some.injEq] at h; subst h; exact .inr valid
  | «end» =>
    simp only [step]
    refine ⟨fun _ => sound_empty, fun _ _ => rfl, by simp, ?_, by simp⟩
    intro i
    have := good.fresh i
    simp only
    omega

/-! ## What the calls and the host see of one event -/

/-- An answer to `call`: any result but the note that the exec waits. -/
def Answers (p : Plan) (call : Nat) : Prop :=
  p.result ≠ .none ∧ p.result ≠ .queued ∧ p.call = some call

/-- C1: an exec or wait call observes a cell from now on, or has its answer, or waits in line. -/
theorem call_observes_or_answered {s : State} (good : Good s) (e : Event) (call : Nat)
    (sent : e = .exec call ∨ ∃ id stop, e = .wait call id stop) :
    (∃ i, ((step s e).1.slots i).observer = some call) ∨ Answers (step s e).2 call ∨
      (step s e).2.result = .queued := by
  have := good.fresh
  rcases sent with h | ⟨id, stop, h⟩ <;> subst h <;> simp only [step]
  · split
    · rename_i i _
      exact .inl ⟨i, by simp [startIn, put]⟩
    · split
      · exact .inr (.inr rfl)
      · exact .inr (.inl (by simp [Answers]))
  · split
    · exact .inr (.inl (by simp [Answers]))
    · rename_i i _
      split
      · exact .inr (.inl (by simp [Answers]))
      · split
        · exact .inr (.inl (by simp [Answers]))
        · split
          · exact .inr (.inl (by simp [Answers]))
          · exact .inl ⟨i, by simp [put]⟩

theorem yieldHeld_plan (x : Slot) (p : Plan) :
    (yieldHeld x p).2 = p ∨ x.holding = true ∧
      (yieldHeld x p).2 = { p with timer := .cancel, result := .yielded, call := x.observer } := by
  unfold yieldHeld yieldTo
  split <;> simp_all

/-- The results that end a call's watch or a cell. -/
def Acts (r : Result) : Prop := r = .yielded ∨ r = .ended ∨ r = .terminated

theorem report_slot (s : State) (k calls : Nat) (ended output : Bool) :
    (step s (.report k ended calls output)).2.slot = k := by
  simp only [step, yieldHeld, yieldTo]
  repeat' split
  all_goals rfl

theorem settled_slot (s : State) (k : Nat) : (step s (.settled k)).2.slot = k := by
  simp only [step, yieldHeld, yieldTo]
  repeat' split
  all_goals rfl

theorem fired_slot (s : State) (k : Nat) (quiet : Bool) :
    (step s (.fired k quiet)).2.slot = k := by
  simp only [step, yieldTo]
  split <;> rfl

/-- An event that starts a cell answers no observer. -/
theorem starts_quietly (s : State) (e : Event)
    (h : (∃ c, e = .exec c) ∨ (∃ c, e = .next c) ∨ ∃ id, e = .thaw id) :
    ¬ Acts (step s e).2.result := by
  rcases h with ⟨_, h⟩ | ⟨_, h⟩ | ⟨_, h⟩ <;> subst h <;> simp only [step, startIn]
  all_goals
    repeat' split
    all_goals simp [Acts]

/-- What one event may do to the cell of a slot: the cell goes on as it was for its observer, the
plan answers the observer and the cell runs on, or the plan frees the slot. -/
theorem slot_after {s : State} (good : Good s) (e : Event) (valid : Valid s e) (i : Nat)
    (live : (s.slots i).id ≠ 0) :
    let x := s.slots i
    let y := (step s e).1.slots i
    let p := (step s e).2
    -- The same cell, which may take an observer.
    (y.id = x.id ∧ y.ended = x.ended ∧
      (p.slot = i → ¬ Acts p.result) ∧
      (y.observer = x.observer ∨ x.observer = none ∧ x.ended = false ∧
        ∃ call id, e = .wait call id false ∧ y.observer = some call ∧ p.timer = .yield)) ∨
    -- The running status.
    (y.id = x.id ∧ x.ended = false ∧ y.ended = false ∧ y.observer = none ∧ x.observer.isSome ∧
      p.slot = i ∧ p.result = .yielded ∧ p.call = x.observer) ∨
    -- The cell ends and waits for a call.
    (y = { id := x.id, ended := true } ∧ x.ended = false ∧ x.observer = none ∧
      p.slot = i ∧ p.result = .none) ∨
    -- A call takes the cell's end.
    (y = {} ∧ p.slot = i ∧ p.free = true ∧ p.result = .ended ∧
      (p.call = x.observer ∧ x.observer.isSome ∧ x.ended = false ∨
        x.ended = true ∧ ∃ call stop, e = .wait call x.id stop ∧ p.call = some call)) ∨
    -- A call terminates the cell.
    (y = {} ∧ p.slot = i ∧ p.free = true ∧ p.stop = true ∧ p.result = .terminated ∧
      x.ended = false ∧ x.observer = none ∧ ∃ call, e = .wait call x.id true ∧ p.call = some call) ∨
    -- The turn ends.
    (y = {} ∧ e = .end ∧ i ∈ p.dropped) := by
  intro x y p
  have inside : i < s.limit := by
    rcases Nat.lt_or_ge i s.limit with h | h
    · exact h
    · exact absurd (by rw [good.bounded i h]) live
  have watched : ∀ k, (s.slots k).holding = true → (s.slots k).observer.isSome = true :=
    fun k h => (good.sound k).timed ▸ (good.sound k).held h
  have started : ∀ k call, freeSlot s = some k → (startIn s k call).1.slots i = s.slots i := by
    intro k call h
    have free := (first_some h).2
    have : i ≠ k := by intro same; subst same; simp at free; exact live free
    simp [startIn, put, this]
  cases e with
  | exec call =>
    refine .inl ?_
    have : y = x := by
      simp only [y, x, step]
      split
      · rename_i k h; exact started k call h
      · split <;> rfl
    have quiet := starts_quietly s (.exec call) (.inl ⟨_, rfl⟩)
    simp [this, p, quiet]
  | next call =>
    refine .inl ?_
    have : y = x := by
      simp only [y, x, step]
      split
      · rename_i k h; exact started k call h
      · split <;> rfl
    have quiet := starts_quietly s (.next call) (.inr (.inl ⟨_, rfl⟩))
    simp [this, p, quiet]
  | thaw id =>
    refine .inl ?_
    have : y = x := by
      simp only [y, x, step]
      split
      · rename_i k h
        have free := (first_some h).2
        have : i ≠ k := by intro same; subst same; simp at free; exact live free
        simp [put, this]
      · rfl
    have quiet := starts_quietly s (.thaw id) (.inr (.inr ⟨_, rfl⟩))
    simp [this, p, quiet]
  | report k ended calls output =>
    obtain ⟨_, runs⟩ := runs_of_busy (good.sound k) valid
    by_cases same : i = k
    · subst same
      simp only [y, x, p, step]
      split
      · split
        · rename_i seen
          exact .inr (.inr (.inr (.inl (by simp [put, seen, runs]))))
        · rename_i unseen
          exact .inr (.inr (.inl (by simp [put, runs]; simpa using unseen)))
      · by_cases hold : (s.slots i).holding = true
        · have seen := watched i hold
          repeat' split
          all_goals simp [Acts, put, yieldHeld, yieldTo, hold, runs, seen]
        · repeat' split
          all_goals simp [Acts, put, yieldHeld, hold, runs]
    · refine .inl ?_
      have : y = x := by
        simp only [y, x, step]
        repeat' split
        all_goals simp [put, same]
      simp [this, p, report_slot, Ne.symm same]
  | settled k =>
    obtain ⟨_, runs⟩ := runs_of_nested (good.sound k) valid
    by_cases same : i = k
    · subst same
      simp only [y, x, p, step]
      by_cases hold : (s.slots i).holding = true
      · have seen := watched i hold
        split <;> simp [Acts, put, yieldHeld, yieldTo, hold, runs, seen]
      · split <;> simp [Acts, put, yieldHeld, hold, runs]
    · refine .inl ?_
      have : y = x := by
        simp only [y, x, step]
        repeat' split
        all_goals simp [put, same]
      simp [this, p, settled_slot, Ne.symm same]
  | fired k quiet =>
    obtain ⟨_, runs⟩ := runs_of_timer (good.sound k) valid
    have seen : (s.slots k).observer.isSome = true := (good.sound k).timed ▸ valid
    by_cases same : i = k
    · subst same
      simp only [y, x, p, step]
      split <;> simp [Acts, put, yieldTo, runs, seen]
    · refine .inl ?_
      have : y = x := by
        simp only [y, x, step]
        split <;> simp [put, same]
      simp [this, p, fired_slot, Ne.symm same]
  | wait call id stop =>
    simp only [y, x, p, step]
    split
    · simp [Acts]
    · rename_i k h
      have found := (first_some h).2
      simp only [Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq] at found
      by_cases same : i = k
      · subst same
        obtain ⟨_, found⟩ := found
        split
        · simp [Acts]
        · rename_i free
          have free : (s.slots i).observer = none := by simpa using free
          split
          · rename_i ended
            simp [Acts, put, ended, found]
          · rename_i runs
            have runs : (s.slots i).ended = false := by simpa using runs
            split
            · rename_i stops
              simp [Acts, put, runs, free, found, stops]
            · rename_i stops
              simp [Acts, put, runs, free, stops]
      · refine .inl ?_
        repeat' split
        all_goals simp [put, same, Ne.symm same]
  | «end» =>
    exact .inr (.inr (.inr (.inr (.inr (by simp [y, p, step, inside, live])))))

/-! ## The laws, one event at a time -/

theorem observes_live {x : Slot} (sound : Sound x) {call : Nat} (h : x.observer = some call) :
    x.id ≠ 0 := by
  intro zero; rw [sound.empty zero] at h; simp at h

/-- C1: an observer keeps its cell until its answer comes or the turn ends. -/
theorem observer_kept {s : State} (good : Good s) (e : Event) (valid : Valid s e) {i call : Nat}
    (watches : (s.slots i).observer = some call) :
    ((step s e).1.slots i).observer = some call ∧ ((step s e).1.slots i).id = (s.slots i).id ∨
      Answers (step s e).2 call ∨ e = .end := by
  have live := observes_live (good.sound i) watches
  rcases slot_after good e valid i live with h | h | h | h | h | h
  · obtain ⟨id, _, _, h | ⟨h, _⟩⟩ := h
    · exact .inl ⟨h.trans watches, id⟩
    · simp [watches] at h
  · exact .inr (.inl (by simp [Answers, h, watches]))
  · simp [watches] at h
  · obtain ⟨_, _, _, result, ⟨h, _⟩ | ⟨ended, _⟩⟩ := h
    · exact .inr (.inl (by simp [Answers, h, result, watches]))
    · have := (good.sound i).quiet ended
      rw [this] at watches; simp at watches
  · simp [watches] at h
  · exact .inr (.inr h.2.1)

/-- A plan that yields, ends or terminates names a live cell. -/
theorem acts_on_live {s : State} (good : Good s) (e : Event) (valid : Valid s e)
    (acts : Acts (step s e).2.result) : (s.slots (step s e).2.slot).id ≠ 0 := by
  cases e with
  | exec c => exact absurd acts (starts_quietly s (.exec c) (.inl ⟨_, rfl⟩))
  | next c => exact absurd acts (starts_quietly s (.next c) (.inr (.inl ⟨_, rfl⟩)))
  | thaw id => exact absurd acts (starts_quietly s (.thaw id) (.inr (.inr ⟨_, rfl⟩)))
  | report k ended calls output => rw [report_slot]; exact (runs_of_busy (good.sound k) valid).1
  | settled k => rw [settled_slot]; exact (runs_of_nested (good.sound k) valid).1
  | fired k quiet => rw [fired_slot]; exact (runs_of_timer (good.sound k) valid).1
  | wait c id stop =>
    revert acts
    simp only [step]
    split
    · simp [Acts]
    · rename_i i h
      have found := (first_some h).2
      simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at found
      intro _
      repeat' split
      all_goals exact found.1
  | «end» => simp [step, Acts] at acts

/-- An event acts on the slot its plan names and on no other. -/
theorem elsewhere (s : State) (e : Event) (going : e ≠ .end) {i : Nat}
    (other : i ≠ (step s e).2.slot) : (step s e).1.slots i = s.slots i := by
  cases e with
  | report k ended calls output =>
    rw [report_slot] at other
    simp only [step]
    repeat' split
    all_goals simp [put, other]
  | settled k =>
    rw [settled_slot] at other
    simp only [step]
    repeat' split
    all_goals simp [put, other]
  | fired k quiet =>
    rw [fired_slot] at other
    simp only [step]
    split <;> simp [put, other]
  | «end» => exact absurd rfl going
  | _ =>
    revert other
    simp only [step, startIn]
    repeat' split
    all_goals
      intro other
      simp only at other
      simp [put, other]

/-- C1: an answered call observes nothing, so no second answer reaches it. -/
theorem answered_observes_nothing {s : State} (good : Good s) (e : Event) (valid : Valid s e)
    {call : Nat} (answer : Answers (step s e).2 call) (j : Nat) :
    ((step s e).1.slots j).observer ≠ some call := by
  intro watches
  obtain ⟨result, queued, to⟩ := answer
  by_cases acts : Acts (step s e).2.result
  · have live := acts_on_live good e valid acts
    have going : e ≠ .end := by intro h; subst h; simp [step] at result
    by_cases same : j = (step s e).2.slot
    · subst same
      rcases slot_after good e valid _ live with h | h | h | h | h | h
      · exact h.2.2.1 rfl acts
      · simp [h] at watches
      · simp [h] at watches
      · rw [h.1] at watches; simp at watches
      · rw [h.1] at watches; simp at watches
      · exact going h.2.1
    · rw [elsewhere s e going same] at watches
      rcases slot_after good e valid _ live with h | h | h | h | h | h
      · exact h.2.2.1 rfl acts
      · exact same (good.calls j _ call watches (h.2.2.2.2.2.2.2.symm.trans to))
      · exact result h.2.2.2.2
      · obtain ⟨_, _, _, _, ⟨h, _⟩ | ⟨_, c, stop, h, h'⟩⟩ := h
        · exact same (good.calls j _ call watches (h.symm.trans to))
        · rw [h'] at to; simp only [Option.some.injEq] at to
          have open_ := valid
          rw [h] at open_
          subst to; exact open_ j watches
      · obtain ⟨_, _, _, _, _, _, _, c, h, h'⟩ := h
        rw [h'] at to; simp only [Option.some.injEq] at to
        have open_ := valid
        rw [h] at open_
        subst to; exact open_ j watches
      · exact going h.2.1
  · -- A refusal changes nothing, and the call that it answers observed nothing.
    cases e with
    | exec c | next c | wait c id stop =>
      revert result queued to watches acts
      simp only [step, startIn]
      repeat' split
      all_goals simp [Acts]
      all_goals
        intro watches to
        subst to
        exact valid j watches
    | thaw id =>
      revert to
      simp only [step]
      split <;> simp
    | report k ended calls output =>
      revert result acts
      simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp [Acts]
    | settled k =>
      revert result acts
      simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp [Acts]
    | fired k quiet =>
      revert result acts
      simp only [step, yieldTo]
      split <;> simp [Acts]
    | «end» => simp [step] at result

/-- C4: the running status goes to the observer of a running cell, which runs on. -/
theorem yields_running {s : State} (good : Good s) (e : Event) (valid : Valid s e)
    (yields : (step s e).2.result = .yielded) :
    let x := s.slots (step s e).2.slot
    let y := (step s e).1.slots (step s e).2.slot
    x.id ≠ 0 ∧ x.ended = false ∧ (step s e).2.call = x.observer ∧ x.observer.isSome ∧
      y.id = x.id ∧ y.ended = false := by
  have live := acts_on_live good e valid (.inl yields)
  rcases slot_after good e valid _ live with h | h | h | h | h | h
  · exact absurd (.inl yields) (h.2.2.1 rfl)
  · exact ⟨live, h.2.1, h.2.2.2.2.2.2.2, h.2.2.2.2.1, h.1, h.2.2.1⟩
  · simp [yields] at h
  · simp [yields] at h
  · simp [yields] at h
  · obtain ⟨_, h, _⟩ := h
    simp [h, step] at yields

/-- C3, C5: an ended cell waits in its slot until a call that names it takes its end, or until the
turn ends. Nothing else frees or changes it. -/
theorem ended_kept {s : State} (good : Good s) (e : Event) (valid : Valid s e) {i : Nat}
    (ended : (s.slots i).ended = true) :
    ((step s e).1.slots i) = s.slots i ∨
      (∃ call stop, e = .wait call (s.slots i).id stop ∧ (step s e).2.result = .ended ∧
        (step s e).2.call = some call ∧ (step s e).2.free = true) ∨ e = .end := by
  have quiet := (good.sound i).quiet ended
  have live : (s.slots i).id ≠ 0 := by
    intro zero; rw [(good.sound i).empty zero] at ended; simp at ended
  have none : (s.slots i).observer = none := by rw [quiet]
  rcases slot_after good e valid i live with h | h | h | h | h | h
  · obtain ⟨id, on, _, _⟩ := h
    have := ((step_good good e valid).sound i).quiet (on.trans ended)
    exact .inl (by rw [this, id]; exact quiet.symm)
  · simp [ended] at h
  · simp [ended] at h
  · obtain ⟨_, _, free, result, ⟨_, _, h⟩ | ⟨_, c, stop, h, call⟩⟩ := h
    · simp [ended] at h
    · exact .inr (.inl ⟨c, stop, h, result, call, free⟩)
  · simp [ended] at h
  · exact .inr (.inr h.2.1)

/-- C6: a terminated cell is gone, and the plan stops it and cancels the nested calls that run. -/
theorem terminated_stops {s : State} (good : Good s) (e : Event) (valid : Valid s e)
    (stops : (step s e).2.result = .terminated) :
    (step s e).1.slots (step s e).2.slot = {} ∧ (step s e).2.stop = true ∧
      (step s e).2.free = true := by
  have live := acts_on_live good e valid (.inr (.inr stops))
  rcases slot_after good e valid _ live with h | h | h | h | h | h
  · exact absurd (.inr (.inr stops)) (h.2.2.1 rfl)
  · simp [stops] at h
  · simp [stops] at h
  · simp [stops] at h
  · exact ⟨h.1, h.2.2.2.1, h.2.2.1⟩
  · obtain ⟨_, h, _⟩ := h
    simp [h, step] at stops

/-- C7: the turn's end leaves no cell, and its plan names each one that lived. -/
theorem end_drops_all {s : State} (good : Good s) (i : Nat) :
    (step s .end).1.slots i = {} ∧ (i ∈ (step s .end).2.dropped ↔ (s.slots i).id ≠ 0) := by
  refine ⟨rfl, ?_⟩
  simp only [step, List.mem_filter, List.mem_range, bne_iff_ne, ne_eq]
  constructor
  · exact fun h => h.2
  · intro live
    refine ⟨?_, live⟩
    rcases Nat.lt_or_ge i s.limit with h | h
    · exact h
    · exact absurd (by rw [good.bounded i h]) live

/-- C10: each observer has a timer that runs. When it fires, the observer has its answer, or the
observer holds and the next firing answers it. A cell that never ends keeps no call open. -/
theorem fires_answer {s : State} (good : Good s) {i call : Nat} (quiet : Bool)
    (watches : (s.slots i).observer = some call) :
    (s.slots i).timer = true ∧
      (Answers (step s (.fired i quiet)).2 call ∨
        quiet = true ∧ (s.slots i).holding = false ∧
          ((step s (.fired i quiet)).1.slots i).holding = true ∧
          ((step s (.fired i quiet)).1.slots i).observer = some call) := by
  refine ⟨by rw [(good.sound i).timed, watches]; rfl, ?_⟩
  simp only [step]
  split
  · rename_i h
    simp only [Bool.and_eq_true, Bool.not_eq_true'] at h
    exact .inr ⟨h.1, h.2, by simp [put], by simp [put, watches]⟩
  · exact .inl (by simp [Answers, yieldTo, watches])

/-- C10: a hold ends with the next output or the next nested call that returns. -/
theorem output_ends_hold {s : State} {i call calls : Nat}
    (watches : (s.slots i).observer = some call) (holds : (s.slots i).holding = true) :
    Answers (step s (.report i false calls true)).2 call ∧
      Answers (step s (.settled i)).2 call := by
  constructor
  · by_cases waits : 0 < (s.slots i).settled <;>
      simp [step, waits, Answers, yieldHeld, yieldTo, holds, watches]
  · simp only [step]
    split <;> simp [Answers, yieldHeld, yieldTo, holds, watches]

/-- C11: an exec starts a cell whenever a slot is free. -/
theorem exec_starts {s : State} {i : Nat} (inside : i < s.limit) (free : (s.slots i).id = 0)
    (call : Nat) : (step s (.exec call)).2.start = true ∧ (step s (.next call)).2.start = true := by
  have : ∃ k, freeSlot s = some k := by
    cases h : freeSlot s with
    | some k => exact ⟨k, rfl⟩
    | none => have := first_none h i inside; simp [free] at this
  obtain ⟨k, h⟩ := this
  simp [step, h, startIn]

/-- C11: an exec that waits has an observed cell to wait for, whose timer runs. -/
theorem line_waits_for_timer {s : State} (good : Good s) (call : Nat)
    (waits : (step s (.exec call)).2.result = .queued ∨
      (step s (.next call)).2.start = false ∧ (step s (.next call)).2.result = .none) :
    ∃ i, (s.slots i).timer = true := by
  have seen : observed s = true := by
    rcases waits with h | h <;> revert h <;> simp only [step, startIn]
    all_goals
      repeat' split
      all_goals simp_all
  simp only [observed, Option.isSome_iff_exists] at seen
  obtain ⟨i, h⟩ := seen
  have := (first_some h).2
  simp only [Bool.and_eq_true] at this
  exact ⟨i, by rw [(good.sound i).timed]; exact this.2⟩

/-- C11: a refused exec finds each slot taken by a cell that no call observes, so none would free
one before the next reply. -/
theorem refused_when_hopeless {s : State} (call : Nat)
    (refused : (step s (.exec call)).2.result = .full ∨ (step s (.next call)).2.result = .full)
    (i : Nat) (inside : i < s.limit) :
    (s.slots i).id ≠ 0 ∧ (s.slots i).observer = none := by
  have both : freeSlot s = none ∧ observed s = false := by
    rcases refused with h | h <;> revert h <;> simp only [step, startIn]
    all_goals
      repeat' split
      all_goals simp_all
  have taken := first_none both.1 i inside
  have live : (s.slots i).id ≠ 0 := by simpa using taken
  refine ⟨live, ?_⟩
  have := both.2
  simp only [observed, Option.isSome_eq_false_iff, Option.isNone_iff_eq_none] at this
  have := first_none this i inside
  simpa [live] using this

/-! ## The laws over a whole session

`Reached s seen taken` says that a turn's events led to `s` from a restart. `seen` lists the cells
that it started, and `taken` those whose end a call took. -/

/-- The cell that an event started. -/
def born (s : State) (e : Event) : List Nat :=
  if (step s e).2.start then [((step s e).1.slots (step s e).2.slot).id] else []

/-- The cell whose end an event gave to a call. -/
def takes (s : State) (e : Event) : List Nat :=
  if (step s e).2.result = .ended then [(s.slots (step s e).2.slot).id] else []

inductive Reached : State → List Nat → List Nat → Prop where
  | restart (limit next : Nat) (some : 0 < next) : Reached { limit, next } [] []
  | event {s seen taken} (e : Event) (before : Reached s seen taken) (valid : Valid s e)
      -- A snapshot thaws once.
      (once : ∀ id, e = .thaw id → ¬ id ∈ seen) :
      Reached (step s e).1 (seen ++ born s e) (taken ++ takes s e)

theorem next_grows (s : State) (e : Event) : s.next ≤ (step s e).1.next := by
  cases e with
  | thaw id =>
    simp only [step]
    split
    · exact Nat.le_max_left _ _
    · exact Nat.le_refl _
  | _ =>
    simp only [step, startIn, put]
    repeat' split
    all_goals simp

/-- A live cell was live in its slot before the event, or the event started it. -/
theorem cell_from {s : State} (good : Good s) (e : Event) (valid : Valid s e) (i : Nat)
    (live : ((step s e).1.slots i).id ≠ 0) :
    ((step s e).1.slots i).id = (s.slots i).id ∨
      (((step s e).1.slots i).id ∈ born s e ∧
        (((step s e).1.slots i).id = s.next ∨ e = .thaw ((step s e).1.slots i).id)) := by
  by_cases was : (s.slots i).id = 0
  · by_cases starts : (step s e).2.start = true
    · by_cases same : i = (step s e).2.slot
      · refine .inr ⟨by simp [born, starts, same], ?_⟩
        subst same
        revert starts live
        cases e with
        | thaw id =>
          simp only [step]
          split <;> simp [put]
        | exec c | next c =>
          simp only [step, startIn]
          repeat' split
          all_goals simp [put]
        | report k ended calls output | settled k | fired k quiet | wait c id stop =>
          simp only [step, yieldHeld, yieldTo]
          repeat' split
          all_goals simp
        | «end» => simp [step]
      · have going : e ≠ .end := by intro h; subst h; simp [step] at starts
        exact .inl (by rw [elsewhere s e going same])
    · exfalso
      revert live
      cases e with
      | report k ended calls output =>
        have := (runs_of_busy (good.sound k) valid).1
        have other : i ≠ k := by intro h; subst h; exact this was
        rw [elsewhere s _ (by simp) (by rw [report_slot]; exact other)]
        simp [was]
      | settled k =>
        have := (runs_of_nested (good.sound k) valid).1
        have other : i ≠ k := by intro h; subst h; exact this was
        rw [elsewhere s _ (by simp) (by rw [settled_slot]; exact other)]
        simp [was]
      | fired k quiet =>
        have := (runs_of_timer (good.sound k) valid).1
        have other : i ≠ k := by intro h; subst h; exact this was
        rw [elsewhere s _ (by simp) (by rw [fired_slot]; exact other)]
        simp [was]
      | wait c id stop =>
        simp only [step]
        split
        · simp [was]
        · rename_i k h
          have found := (first_some h).2
          simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at found
          have other : i ≠ k := by intro h; subst h; exact found.1 was
          repeat' split
          all_goals simp [put, other, was]
      | «end» => simp [step]
      | _ =>
        revert starts
        simp only [step, startIn]
        repeat' split
        all_goals simp [was]
  · rcases slot_after good e valid i was with h | h | h | h | h | h
    · exact .inl h.1
    · exact .inl h.1
    · exact .inl (by rw [h.1])
    all_goals rw [h.1] at live; simp at live

/-- A started cell has a new id. -/
theorem born_fresh {s : State} (good : Good s) (e : Event) {id : Nat} (h : id ∈ born s e) :
    (id = s.next ∨ e = .thaw id) ∧ id < (step s e).1.next := by
  have := good.fresh
  revert h
  simp only [born]
  split
  · rename_i starts
    intro h
    simp only [List.mem_singleton] at h
    subst h
    revert starts
    cases e with
    | thaw id =>
      simp only [step]
      split
      · simp [put]; omega
      · simp
    | exec c | next c =>
      simp only [step, startIn]
      repeat' split
      all_goals simp [put]
    | report k ended calls output | settled k | fired k quiet | wait c id stop =>
      simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp
    | «end» => simp [step]
  · simp

structure Kept (s : State) (seen taken : List Nat) : Prop where
  good : Good s
  live : ∀ i, (s.slots i).id ≠ 0 → (s.slots i).id ∈ seen
  small : ∀ id, id ∈ seen → id < s.next
  spent : ∀ id, id ∈ taken → id ∈ seen ∧ id ≠ 0 ∧ ∀ i, (s.slots i).id ≠ id
  once : taken.Nodup

theorem reached_kept {s : State} {seen taken : List Nat} (h : Reached s seen taken) :
    Kept s seen taken := by
  induction h with
  | restart limit next some =>
    refine ⟨⟨fun _ => sound_empty, fun _ _ => rfl, by simp, ?_, by simp⟩, by simp, by simp,
      by simp, .nil⟩
    intro i; exact some
  | @event s seen taken e _ valid once ih =>
    have good := step_good ih.good e valid
    have grows := next_grows s e
    -- What the event took lived until now and is gone.
    have took : ∀ id, id ∈ takes s e →
        id ∈ seen ∧ id ≠ 0 ∧ (∀ i, ((step s e).1.slots i).id ≠ id) ∧ ∃ i, (s.slots i).id = id := by
      intro id h
      revert h
      simp only [takes]
      split
      · rename_i ended
        intro h
        simp only [List.mem_singleton] at h
        have live := acts_on_live ih.good e valid (.inr (.inl ended))
        have going : e ≠ .end := by intro h; subst h; simp [step] at ended
        have gone : (step s e).1.slots (step s e).2.slot = {} := by
          rcases slot_after ih.good e valid _ live with h | h | h | h | h | h
          · exact absurd (.inr (.inl ended)) (h.2.2.1 rfl)
          · simp [ended] at h
          · simp [ended] at h
          · exact h.1
          · exact h.1
          · exact h.1
        subst h
        refine ⟨ih.live _ live, live, ?_, _, rfl⟩
        intro i same
        by_cases at_ : i = (step s e).2.slot
        · subst at_; rw [gone] at same; exact live same.symm
        · rw [elsewhere s e going at_] at same
          exact at_ (ih.good.one i _ (by rw [same]; exact live) same)
      · simp
    refine ⟨good, ?_, ?_, ?_, ?_⟩
    · intro i live
      rcases cell_from ih.good e valid i live with h | h
      · rw [h] at live ⊢
        exact List.mem_append_left _ (ih.live i live)
      · exact List.mem_append_right _ h.1
    · intro id h
      rcases List.mem_append.mp h with h | h
      · exact Nat.lt_of_lt_of_le (ih.small id h) grows
      · exact (born_fresh ih.good e h).2
    · intro id h
      rcases List.mem_append.mp h with h | h
      · obtain ⟨old, zero, away⟩ := ih.spent id h
        refine ⟨List.mem_append_left _ old, zero, ?_⟩
        intro i same
        rcases cell_from ih.good e valid i (by rw [same]; exact zero) with h | ⟨_, h | h⟩
        · exact away i (h.symm.trans same)
        · have := ih.small id old
          omega
        · rw [same] at h
          exact once id h old
      · obtain ⟨old, zero, away, _⟩ := took id h
        exact ⟨List.mem_append_left _ old, zero, away⟩
    · rw [List.nodup_append]
      refine ⟨ih.once, ?_, ?_⟩
      · simp only [takes]; split <;> simp
      · intro a left b right same
        subst same
        obtain ⟨_, _, _, i, h⟩ := took a right
        exact (ih.spent a left).2.2 i h

/-- C3: a cell's end goes to at most one call, over any number of cells, calls and restarts of the
core between turns. -/
theorem end_taken_once {s : State} {seen taken : List Nat} (h : Reached s seen taken) :
    taken.Nodup := (reached_kept h).once

/-- Every law of one event holds in every state that a session reaches. -/
theorem reached_good {s : State} {seen taken : List Nat} (h : Reached s seen taken) :
    Good s := (reached_kept h).good

/-! ## C2: one operation in flight -/

/-- The cell operations in flight for each slot after an event: the plan sends one and an answer
returns one, and a stop or the turn's end drops the rest. -/
def flight (f : Nat → Nat) (s : State) (e : Event) (i : Nat) : Nat :=
  let p := (step s e).2
  let answered := match e with
    | .report k _ _ _ => if k = i then 1 else 0
    | _ => 0
  if e matches .end ∨ (p.stop = true ∧ p.slot = i) then 0
  else f i - answered + if (p.start || p.resolve) = true ∧ p.slot = i then 1 else 0

/-- C2: the operations in flight for a cell are its busy bit, so there is never a second one. -/
theorem one_operation {s : State} (good : Good s) (e : Event) (valid : Valid s e) (f : Nat → Nat)
    (before : ∀ i, f i = (s.slots i).busy.toNat) (i : Nat) :
    flight f s e i = ((step s e).1.slots i).busy.toNat := by
  have here := before i
  -- A free slot has none in flight, and the first operation of its new cell is the only one.
  have start : ∀ k, freeSlot s = some k → (s.slots k).busy = false := by
    intro k h
    rw [(good.sound k).empty (by simpa using (first_some h).2)]
  cases e with
  | exec c | next c =>
    cases h : freeSlot s with
    | none => cases o : observed s <;> simp [flight, step, h, o, here]
    | some k =>
      by_cases same : i = k
      · subst same; simp [flight, step, h, startIn, put, here, start i h]
      · simp [flight, step, h, startIn, put, same, Ne.symm same, here]
  | thaw id =>
    cases h : freeSlot s with
    | none => simp [flight, step, h, here]
    | some k =>
      by_cases same : i = k
      · subst same; simp [flight, step, h, put, here, start i h]
      · simp [flight, step, h, put, same, Ne.symm same, here]
  | report k ended calls output =>
    have busy : (s.slots k).busy = true := valid
    by_cases same : i = k
    · subst same
      rw [busy] at here
      simp only [flight, step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp_all [put]
    · simp only [flight, elsewhere s (.report k ended calls output) (by simp)
        (by rw [report_slot]; exact same)]
      simp [report_slot, Ne.symm same, here]
  | settled k =>
    by_cases same : i = k
    · subst same
      simp only [flight, step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp_all [put]
    · simp only [flight, elsewhere s (.settled k) (by simp) (by rw [settled_slot]; exact same)]
      simp [settled_slot, Ne.symm same, here]
  | fired k quiet =>
    by_cases same : i = k
    · subst same
      simp only [flight, step, yieldTo]
      split <;> simp [put, here]
    · simp only [flight, elsewhere s (.fired k quiet) (by simp) (by rw [fired_slot]; exact same)]
      simp [fired_slot, Ne.symm same, here]
  | wait c id stop =>
    cases h : first s fun x => x.id != 0 && x.id == id with
    | none => simp [flight, step, h, here]
    | some k =>
      by_cases same : i = k
      · subst same
        cases w : (s.slots i).observer with
        | some _ => simp [flight, step, h, w, here]
        | none =>
          cases ended : (s.slots i).ended with
          | true =>
            have := (good.sound i).quiet ended
            rw [this] at here
            simp [flight, step, h, w, ended, put, here]
          | false => cases stop <;> simp [flight, step, h, w, ended, put, here]
      · cases w : (s.slots k).observer <;> cases ended : (s.slots k).ended <;> cases stop <;>
          simp [flight, step, h, w, ended, put, same, Ne.symm same, here]
  | «end» => simp [flight, step]

/-! ## The line of exec calls

`offer` is `pump` of `src/cells/cells.zig`, which the engine runs after every event. -/

/-- A turn's cells and the exec calls that wait for a slot, oldest first. -/
structure World where
  s : State
  line : List Nat

/-- Offers the oldest waiting call a slot until one waits on. -/
def offer (s : State) : List Nat → World
  | [] => ⟨s, []⟩
  | c :: rest =>
    if (step s (.next c)).2.result = .none ∧ (step s (.next c)).2.start = false then ⟨s, c :: rest⟩
    else offer (step s (.next c)).1 rest

/-- One event: an exec past the limit joins the end of the line, and the turn's end clears it. -/
def advance (w : World) (e : Event) : World :=
  let line := match e with
    | .exec c => if (step w.s e).2.result = .queued then w.line ++ [c] else w.line
    | .end => []
    | _ => w.line
  offer (step w.s e).1 line

/-- What holds between two events. -/
structure Lined (w : World) : Prop where
  good : Good w.s
  /-- C11: a call waits only while each slot is taken and an observed cell can free one. -/
  pumped : w.line ≠ [] → freeSlot w.s = none ∧ observed w.s = true
  apart : ∀ c ∈ w.line, ∀ i, (w.s.slots i).observer ≠ some c
  nodup : w.line.Nodup

theorem next_waits {s : State} {c : Nat}
    (waits : (step s (.next c)).2.result = .none ∧ (step s (.next c)).2.start = false) :
    freeSlot s = none ∧ observed s = true := by
  revert waits
  simp only [step, startIn]
  repeat' split
  all_goals simp_all

theorem next_observers {s : State} {c d i : Nat} (other : d ≠ c)
    (free : ∀ j, (s.slots j).observer ≠ some d) :
    ((step s (.next c)).1.slots i).observer ≠ some d := by
  simp only [step, startIn]
  repeat' split
  all_goals simp only [put]
  all_goals first
    | exact free i
    | (split
       · simp [Ne.symm other]
       · exact free i)

theorem offer_lined {line : List Nat} : ∀ {s : State}, Good s →
    (∀ c ∈ line, ∀ i, (s.slots i).observer ≠ some c) → line.Nodup → Lined (offer s line) := by
  induction line with
  | nil => intro s good _ _; exact ⟨good, by simp [offer], by simp [offer], by simp [offer]⟩
  | cons c rest ih =>
    intro s good apart nodup
    rw [offer]
    split
    · next waits => exact ⟨good, fun _ => next_waits waits, apart, nodup⟩
    · have := List.nodup_cons.1 nodup
      apply ih (step_good good (.next c) (apart c List.mem_cons_self)) _ this.2
      intro d m i
      exact next_observers (by intro h; subst h; exact this.1 m)
        (apart d (List.mem_cons_of_mem _ m))

/-- What the engine promises of an event while calls wait: a new call is not one of them. -/
def Asked (w : World) (e : Event) : Prop :=
  Valid w.s e ∧ (∀ c, e = .exec c → c ∉ w.line) ∧ (∀ c, e ≠ .next c) ∧
    (∀ c id stop, e = .wait c id stop → c ∉ w.line)

/-- Every event keeps the line in order and the slots offered. -/
theorem advance_lined {w : World} (h : Lined w) (e : Event) (asked : Asked w e) :
    Lined (advance w e) := by
  obtain ⟨valid, fresh, no_next, unwaited⟩ := asked
  have good := step_good h.good e valid
  have old : ∀ c ∈ w.line, ∀ i, ((step w.s e).1.slots i).observer ≠ some c := by
    intro c m i watches
    by_cases live : (w.s.slots i).id = 0
    · -- A cell that starts now is observed by its own call.
      have none : (w.s.slots i) = {} := (h.good.sound i).empty live
      revert watches
      cases e with
      | exec d =>
        have other : d ≠ c := by intro x; subst x; exact fresh d rfl m
        simp only [step, startIn]
        repeat' split
        all_goals simp only [put]
        all_goals first
          | exact h.apart c m i
          | (split
             · simp [other]
             · exact h.apart c m i)
      | next d => exact absurd rfl (no_next d)
      | thaw id =>
        simp only [step]
        repeat' split
        all_goals simp only [put]
        all_goals first
          | exact h.apart c m i
          | (split
             · simp
             · exact h.apart c m i)
      | wait d id stop =>
        have other : d ≠ c := by intro x; subst x; exact unwaited d id stop rfl m
        simp only [step]
        repeat' split
        all_goals try simp only [put]
        all_goals first
          | exact h.apart c m i
          | (split
             · simp [other]
             · exact h.apart c m i)
      | report k ended calls output =>
        by_cases same : i = k
        · subst same; have := valid; simp [Valid, none] at this
        · rw [elsewhere w.s _ (by simp) (by rw [report_slot]; exact same)]; exact h.apart c m i
      | settled k =>
        by_cases same : i = k
        · subst same; have := valid; simp [Valid, none] at this
        · rw [elsewhere w.s _ (by simp) (by rw [settled_slot]; exact same)]; exact h.apart c m i
      | fired k quiet =>
        by_cases same : i = k
        · subst same; have := valid; simp [Valid, none] at this
        · rw [elsewhere w.s _ (by simp) (by rw [fired_slot]; exact same)]; exact h.apart c m i
      | «end» => simp [step]
    · have before := h.apart c m i
      rcases slot_after h.good e valid i live with x | x | x | x | x | x
      · obtain ⟨_, _, _, x | ⟨_, _, d, id, x, y, _⟩⟩ := x
        · exact before (x.symm.trans watches)
        · rw [y] at watches
          simp only [Option.some.injEq] at watches
          subst watches; exact unwaited d id false x m
      · rw [x.2.2.2.1] at watches; simp at watches
      · rw [x.1] at watches; simp at watches
      · rw [x.1] at watches; simp at watches
      · rw [x.1] at watches; simp at watches
      · rw [x.1] at watches; simp at watches
  unfold advance
  apply offer_lined good
  · intro c m i
    cases e with
    | exec d =>
      simp only at m
      split at m
      · next queued =>
        rcases List.mem_append.1 m with m | m
        · exact old c m i
        · have : c = d := by simpa using m
          subst this
          have full : (step w.s (.exec c)).1 = w.s := by
            revert queued; simp only [step, startIn]; repeat' split
            all_goals simp_all
          rw [full]; exact valid i
      · exact old c m i
    | «end» => simp at m
    | _ => exact old c m i
  · cases e with
    | exec d =>
      simp only
      split
      · rw [List.nodup_append]
        refine ⟨h.nodup, by simp, ?_⟩
        intro a m b n
        have : b = d := by simpa using n
        subst this; intro x; subst x; exact fresh a rfl m
      · exact h.nodup
    | «end» => simp
    | _ => exact h.nodup

/-- C11: the calls that leave the line are the oldest, in call order. -/
theorem line_in_order (s : State) (line : List Nat) :
    ∃ gone, line = gone ++ (offer s line).line := by
  induction line generalizing s with
  | nil => exact ⟨[], by simp [offer]⟩
  | cons c rest ih =>
    rw [offer]
    split
    · exact ⟨[], rfl⟩
    · obtain ⟨gone, h⟩ := ih (step s (.next c)).1
      exact ⟨c :: gone, by rw [List.cons_append, ← h]⟩

/-- C11: an exec that comes while others wait starts nothing and joins the end of the line. -/
theorem no_overtaking {w : World} (h : Lined w) (waits : w.line ≠ []) (c : Nat) :
    (step w.s (.exec c)).2.start = false ∧ (advance w (.exec c)).line = w.line ++ [c] := by
  obtain ⟨full, seen⟩ := h.pumped waits
  have plan : step w.s (.exec c) = (w.s, { result := .queued, call := some c }) := by
    simp [step, full, seen]
  refine ⟨by rw [plan], ?_⟩
  simp only [advance, plan, ite_true]
  cases line : w.line with
  | nil => exact absurd line waits
  | cons d rest => simp [offer, step, full, seen]

/-! ### Every call gets its result

The answers of the host take a rank down to 0: 3 for each waiting call, 2 for each observer and 1
for one that holds. -/

def weight (x : Slot) : Nat := if x.observer.isSome then (if x.holding then 1 else 2) else 0

def total (f : Nat → Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => total f n + f n

def rank (w : World) : Nat := 3 * w.line.length + total (fun i => weight (w.s.slots i)) w.s.limit

theorem total_put (s : State) (i : Nat) (y : Slot) (n : Nat) :
    total (fun j => weight ((put s i y).slots j)) n + (if i < n then weight (s.slots i) else 0) =
      total (fun j => weight (s.slots j)) n + (if i < n then weight y else 0) := by
  induction n with
  | zero => simp [total]
  | succ n ih =>
    simp only [total]
    by_cases h : i = n
    · subst h; simp [put] at ih ⊢; omega
    · have : (put s i y).slots n = s.slots n := by simp [put, Ne.symm h]
      rw [this]
      by_cases less : i < n
      · simp [less, Nat.lt_succ_of_lt less] at ih ⊢; omega
      · have : ¬ i < n + 1 := by omega
        simp [less, this] at ih ⊢; omega

theorem total_zero {f : Nat → Nat} {n : Nat} (h : total f n = 0) {i : Nat} (inside : i < n) :
    f i = 0 := by
  induction n with
  | zero => omega
  | succ n ih =>
    simp only [total] at h
    by_cases same : i = n
    · subst same; omega
    · exact ih (by omega) (by omega)

/-- An answer of the host: a report, a nested call that returned, or a timer that fired. -/
def Hosted : Event → Prop
  | .report .. | .settled _ | .fired .. => True
  | _ => False

/-- An answer of the host changes one slot. It lowers the slot's weight, or keeps the observer. A
timer that fires lowers it. -/
theorem hosted_step {s : State} (good : Good s) (e : Event) (hosted : Hosted e)
    (valid : Valid s e) : ∃ i y, i < s.limit ∧ (step s e).1 = put s i y ∧
      (y.observer = none ∨ y.observer = (s.slots i).observer) ∧
      (weight y < weight (s.slots i) ∨ (∀ k quiet, e ≠ .fired k quiet) ∧
        weight y = weight (s.slots i) ∧ y.observer = (s.slots i).observer) := by
  have inside : ∀ i, (s.slots i).id ≠ 0 → i < s.limit := by
    intro i live
    rcases Nat.lt_or_ge i s.limit with h | h
    · exact h
    · exact absurd (by rw [good.bounded i h]) live
  cases e with
  | report k ended calls output =>
    refine ⟨k, (step s (.report k ended calls output)).1.slots k,
      inside k (runs_of_busy (good.sound k) valid).1, ?_, ?_, ?_⟩
    · simp only [step]
      repeat' split
      all_goals simp [put]
    · simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp_all [put]
    · have := (good.sound k).held
      have := (good.sound k).timed
      simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp_all [put, weight]
      all_goals (try (split <;> simp))
  | settled k =>
    refine ⟨k, (step s (.settled k)).1.slots k,
      inside k (runs_of_nested (good.sound k) valid).1, ?_, ?_, ?_⟩
    · simp only [step]
      repeat' split
      all_goals simp [put]
    · simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp_all [put]
    · have := (good.sound k).held
      have := (good.sound k).timed
      simp only [step, yieldHeld, yieldTo]
      repeat' split
      all_goals simp_all [put, weight]
  | fired k quiet =>
    refine ⟨k, (step s (.fired k quiet)).1.slots k,
      inside k (runs_of_timer (good.sound k) valid).1, ?_, ?_, ?_⟩
    · simp only [step]
      repeat' split
      all_goals simp [put]
    · simp only [step, yieldTo]
      repeat' split
      all_goals simp_all [put]
    · have timed := (good.sound k).timed
      have on : (s.slots k).timer = true := valid
      rw [on] at timed
      simp only [step, yieldTo]
      repeat' split
      all_goals simp_all [put, weight]
      all_goals (try (split <;> simp))
  | _ => exact absurd hosted (by simp [Hosted])

/-- The offer never raises the rank, and lowers it when a call leaves the line. -/
theorem offer_rank (line : List Nat) : ∀ {s : State}, Good s →
    (∀ c ∈ line, ∀ i, (s.slots i).observer ≠ some c) → line.Nodup →
    offer s line = ⟨s, line⟩ ∨ rank (offer s line) < rank ⟨s, line⟩ := by
  induction line with
  | nil => intro s _ _ _; exact .inl rfl
  | cons c rest ih =>
    intro s good apart nodup
    rw [offer]
    split
    · exact .inl rfl
    · have parts := List.nodup_cons.1 nodup
      have less : rank ⟨(step s (.next c)).1, rest⟩ < rank ⟨s, c :: rest⟩ := by
        cases free : freeSlot s with
        | some i =>
          have inside := (first_some free).1
          let x : Slot := { id := s.next, observer := some c, busy := true, timer := true }
          have sum := total_put s i x s.limit
          simp only [inside, ite_true] at sum
          have two : weight x = 2 := rfl
          have slots : (step s (.next c)).1.slots = (put s i x).slots := by
            simp [step, free, startIn, x]
          have limit : (step s (.next c)).1.limit = s.limit := by simp [step, free, startIn, put]
          simp only [rank, slots, limit, List.length_cons]
          omega
        | none =>
          have same : (step s (.next c)).1 = s := by
            simp only [step, free]; split <;> rfl
          rw [same]; simp [rank]
      right
      have := ih (step_good good (.next c) (apart c List.mem_cons_self))
        (fun d m i => next_observers (by intro h; subst h; exact parts.1 m)
          (apart d (List.mem_cons_of_mem _ m))) parts.2
      rcases this with same | lower
      · rw [same]; exact less
      · omega

/-- An answer of the host lowers the rank, or changes no observer and no timer. A timer that fires
lowers it. -/
theorem advance_rank {w : World} (h : Lined w) (e : Event) (hosted : Hosted e)
    (valid : Valid w.s e) : rank (advance w e) < rank w ∨
      (∀ k quiet, e ≠ .fired k quiet) ∧ rank (advance w e) = rank w ∧
        ∀ i, ((advance w e).s.slots i).observer = (w.s.slots i).observer := by
  have after : advance w e = offer (step w.s e).1 w.line := by
    cases e <;> simp_all [Hosted, advance]
  obtain ⟨i, y, inside, put_, keep, change⟩ := hosted_step h.good e hosted valid
  have sum := total_put w.s i y w.s.limit
  simp only [inside, ite_true] at sum
  have limit : (put w.s i y).limit = w.s.limit := rfl
  have old : ∀ c ∈ w.line, ∀ j, ((step w.s e).1.slots j).observer ≠ some c := by
    intro c m j
    rw [put_]
    by_cases same : j = i
    · subst same
      simp only [put, ite_true]
      rcases keep with n | n
      · simp [n]
      · rw [n]; exact h.apart c m j
    · simp only [put, same, ite_false]; exact h.apart c m j
  have offered := offer_rank w.line (step_good h.good e valid) old h.nodup
  rw [after]
  rw [put_] at offered ⊢
  have r : rank ⟨put w.s i y, w.line⟩ + weight (w.s.slots i) = rank w + weight y := by
    simp only [rank, limit]; omega
  rcases offered with same | less
  · rw [same]
    rcases change with less | ⟨quiet, equal, keeps⟩
    · left; omega
    · refine .inr ⟨quiet, by omega, ?_⟩
      intro j
      by_cases here : j = i
      · subst here; simpa [put] using keeps
      · simp [put, here]
  · left
    rcases change with x | ⟨_, x, _⟩ <;> omega

/-- C10 and C11: once the reply's calls are out, every one gets its result, for any number of cells,
calls and slots. `run` is a turn whose events are answers of the host. The one promise of the host is
`fair`: a timer that runs fires, unless it stops first. An exec in the line needs no promise of its
own, since some observed cell keeps its slot. -/
theorem every_call_answered (run : Nat → World) (event : Nat → Event) (first : Lined (run 0))
    (goes : ∀ n, run (n + 1) = advance (run n) (event n))
    (hosted : ∀ n, Hosted (event n)) (valid : ∀ n, Valid (run n).s (event n))
    (fair : ∀ n i, ((run n).s.slots i).timer = true →
      ∃ m, n ≤ m ∧ ((∃ quiet, event m = .fired i quiet) ∨ ((run m).s.slots i).timer = false)) :
    ∃ n, (run n).line = [] ∧ ∀ i, ((run n).s.slots i).observer = none := by
  have lined : ∀ n, Lined (run n) := by
    intro n
    induction n with
    | zero => exact first
    | succ n ih =>
      rw [goes]
      refine advance_lined ih _ ⟨valid n, fun c x => ?_, fun c x => ?_, fun c id stop x => ?_⟩
      all_goals have := hosted n; rw [x] at this; simp [Hosted] at this
  -- From `n` to `m` the rank falls, or each observer stays.
  have falls : ∀ n k, rank (run (n + k)) < rank (run n) ∨ rank (run (n + k)) = rank (run n) ∧
      ∀ i, ((run (n + k)).s.slots i).observer = ((run n).s.slots i).observer := by
    intro n k
    induction k with
    | zero => exact .inr ⟨rfl, fun _ => rfl⟩
    | succ k ih =>
      have := advance_rank (lined (n + k)) (event (n + k)) (hosted _) (valid _)
      rw [← goes] at this
      rw [← Nat.add_assoc]
      rcases this with a | ⟨_, a, same⟩ <;> rcases ih with b | ⟨b, same'⟩
      · left; omega
      · left; omega
      · left; omega
      · exact .inr ⟨by omega, fun i => (same i).trans (same' i)⟩
  have search : ∀ r n, rank (run n) ≤ r →
      ∃ n, (run n).line = [] ∧ ∀ i, ((run n).s.slots i).observer = none := by
    intro r
    induction r with
    | zero =>
      intro n low
      refine ⟨n, ?_, ?_⟩
      · have : (run n).line.length = 0 := by simp only [rank] at low; omega
        exact List.length_eq_zero_iff.1 this
      · intro i
        rcases Nat.lt_or_ge i (run n).s.limit with h | h
        · have := total_zero (f := fun j => weight ((run n).s.slots j))
            (by simp only [rank] at low; omega) h
          simp only [weight] at this
          cases seen : ((run n).s.slots i).observer with
          | none => rfl
          | some c => simp [seen] at this; split at this <;> omega
        · rw [(lined n).good.bounded i h]
    | succ r ih =>
      intro n low
      by_cases done : (run n).line = [] ∧ ∀ i, ((run n).s.slots i).observer = none
      · exact ⟨n, done⟩
      · have seen : ∃ i, ((run n).s.slots i).observer.isSome = true := by
          by_cases empty : (run n).line = []
          · refine Classical.byContradiction fun none => done ⟨empty, fun i => ?_⟩
            cases h : ((run n).s.slots i).observer with
            | none => rfl
            | some c => exact absurd ⟨i, by simp [h]⟩ none
          · have := ((lined n).pumped empty).2
            simp only [observed, Option.isSome_iff_exists] at this
            obtain ⟨i, h⟩ := this
            have := (first_some h).2
            simp only [Bool.and_eq_true] at this
            exact ⟨i, this.2⟩
        obtain ⟨i, seen⟩ := seen
        obtain ⟨m, after, ends⟩ := fair n i (by rw [((lined n).good.sound i).timed]; exact seen)
        obtain ⟨k, rfl⟩ := Nat.le.dest after
        rcases falls n k with less | ⟨equal, same⟩
        · exact ih (n + k) (by omega)
        · rcases ends with ⟨quiet, fires⟩ | off
          · have := advance_rank (lined (n + k)) (event (n + k)) (hosted _) (valid _)
            rw [← goes] at this
            rcases this with less | ⟨never, _⟩
            · exact ih (n + k + 1) (by omega)
            · exact absurd fires (never i quiet)
          · rw [((lined (n + k)).good.sound i).timed, same i, seen] at off
            simp at off
  exact search _ 0 (Nat.le_refl _)
