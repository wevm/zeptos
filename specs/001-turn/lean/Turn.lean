/-
A turn ends, for every cap and every number of tool calls. `Turn.tla` model-checks the laws with
at most 8 model calls and 64 tool calls in a reply. This file proves them with no bound, in core
Lean with no library.

`step` is `step` of `src/core/turn.zig`, rule for rule. `rank` bounds the events that a turn can
still accept. Every event that changes the state lowers it (`step_lowers_rank`), so a run accepts
at most `1 + M * (T + 3) + 2` events (`accepted_bounded`), where `M` is the cap on model calls and
`T` the most tool calls in a reply. `tests/labs/turn_model_lab.zig` compares `step` here with the
Zig code.
-/

inductive Phase where
  | queued | calling | holding | stopping | tools
  | completed | failed | cancelled | yielded
  deriving DecidableEq, Repr

inductive Reason where
  | none | model | cut_off | model_calls
  deriving DecidableEq, Repr

structure State where
  phase : Phase := .queued
  pending : Nat := 0
  sent : Nat := 0
  reason : Reason := .none
  schema : Bool := false
  output : Bool := false
  enforced : Bool := false
  stop : Bool := false
  continues : Nat := 0
  deriving DecidableEq

/-- The limits a host sets: model calls per turn, and Stop hook continuations per turn. -/
structure Limits where
  calls : Nat
  continues : Nat

inductive Event where
  | start (schema stop : Bool)
  | reply (calls : Nat)
  | cut_off
  | model_failed
  | tool_done
  | output
  | held (notices : Bool)
  | stopped (blocked : Bool)
  | cancel
  | yield
  deriving DecidableEq

structure Plan where
  send : Bool := false
  run_tools : Nat := 0
  hold : Bool := false
  finished : Bool := false
  enforce : Bool := false
  stop : Bool := false
  yielded : Bool := false
  deriving DecidableEq

def Phase.terminal : Phase → Bool
  | .completed | .failed | .cancelled => true
  | _ => false

def finish (s : State) (phase : Phase) (reason : Reason) : State × Plan :=
  ({ s with
      phase, reason
      pending := if phase = .cancelled then s.pending else 0 }, { finished := true })

def sendNext (l : Limits) (s : State) : State × Plan :=
  if l.calls ≤ s.sent then finish s .failed .model_calls
  else ({ s with phase := .calling, sent := s.sent + 1 }, { send := true })

def complete (s : State) : State × Plan :=
  if s.stop then ({ s with phase := .stopping }, { stop := true })
  else finish s .completed .none

def step (l : Limits) (s : State) (e : Event) : State × Plan :=
  match s.phase, e with
  | .yielded, _ => (s, {})
  | .completed, .tool_done | .failed, .tool_done | .cancelled, .tool_done =>
    ({ s with pending := s.pending - 1 }, {})
  | .completed, _ | .failed, _ | .cancelled, _ => (s, {})
  | .queued, .start schema stop => sendNext l { s with schema, stop }
  | .calling, .reply n =>
    if n = 0 then ({ s with phase := .holding }, { hold := true })
    else ({ s with phase := .tools, pending := n }, { run_tools := n })
  | .calling, .cut_off => finish s .failed .cut_off
  | .calling, .model_failed => finish s .failed .model
  | .holding, .held true => sendNext l s
  | .holding, .held false =>
    if s.schema && !s.output && !s.enforced then
      let next := sendNext l { s with enforced := true }
      (next.1, { next.2 with enforce := true })
    else complete s
  | .stopping, .stopped blocked =>
    if blocked && decide (s.continues < l.continues) then
      sendNext l { s with continues := s.continues + 1 }
    else finish s .completed .none
  | .tools, .tool_done =>
    if s.pending = 0 then (s, {})
    else if 1 < s.pending then ({ s with pending := s.pending - 1 }, {})
    else if s.output then ({ s with pending := 0, phase := .holding }, { hold := true })
    else sendNext l { s with pending := 0 }
  | .tools, .output =>
    if s.pending = 0 || !s.schema then (s, {}) else ({ s with output := true }, {})
  | _, .cancel => finish s .cancelled .none
  | .calling, .yield =>
    if s.sent < 2 then (s, {}) else ({ s with phase := .yielded }, { yielded := true })
  | _, _ => (s, {})

/-- The state after `es`, from `s`. -/
def run (l : Limits) (s : State) : List Event → State
  | [] => s
  | e :: es => run l (step l s e).1 es

/-! ## The invariant every reachable state keeps -/

structure Good (l : Limits) (s : State) : Prop where
  sent : s.sent ≤ l.calls
  queued : s.phase = .queued → s.sent = 0 ∧ s.pending = 0 ∧ s.schema = false ∧ s.output = false
  pending : s.pending ≠ 0 → s.phase = .tools ∨ s.phase = .cancelled
  output : s.output = true → s.schema = true
  enforced : s.enforced = true → s.schema = true
  continues : s.continues ≤ l.continues

theorem good_init (l : Limits) : Good l {} := by
  constructor <;> simp

theorem good_send (l : Limits) (s : State) (h1 : s.sent ≤ l.calls) (h2 : s.pending = 0)
    (h3 : s.output = true → s.schema = true) (h4 : s.enforced = true → s.schema = true)
    (h5 : s.continues ≤ l.continues) : Good l (sendNext l s).1 := by
  unfold sendNext finish
  split <;> constructor <;> simp_all
  omega

/-- L4 for every cap: `sent` never passes it. The rest of `Good` supports the proofs below. -/
theorem good_step (l : Limits) (s : State) (e : Event) (h : Good l s) :
    Good l (step l s e).1 := by
  have h' := h
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h'
  unfold step complete
  split
  all_goals first
    | exact h
    | (repeat' split) <;> first
        | exact h
        | (apply good_send <;> simp_all <;> omega)
        | (constructor <;> simp_all [finish] <;> omega)

theorem good_run (l : Limits) (es : List Event) (s : State) (h : Good l s) :
    Good l (run l s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (good_step l s e h)

/-! ## Rank: how many events a turn can still accept -/

/-- The events left in a phase, for a cap of `T` tool calls in a reply. Each model call left costs
at most a reply, `T` results, a hold answer, and a Stop hook answer. The last 1 is a cancel or a
yield, and an output report costs one once per turn. -/
def rank (l : Limits) (T : Nat) (s : State) : Nat :=
  let rounds := (l.calls - s.sent) * (T + 3)
  let extra := if s.output then 1 else 2
  match s.phase with
  | .queued => 1 + rounds + extra
  | .calling => rounds + (T + 3) + extra
  | .tools => rounds + s.pending + 2 + extra
  | .holding => rounds + 2 + extra
  | .stopping => rounds + 1 + extra
  | .completed | .failed | .cancelled => s.pending
  | .yielded => 0

/-- Whether a reply in `e` carries at most `T` tool calls. -/
def Event.within (T : Nat) : Event → Prop
  | .reply n => n ≤ T
  | _ => True

/-- The next call, or the failure past the cap, costs no more than the rounds left. -/
theorem rank_send (l : Limits) (T : Nat) (s : State) :
    rank l T (sendNext l s).1 ≤ (l.calls - s.sent) * (T + 3) + if s.output then 1 else 2 := by
  unfold sendNext finish
  split
  · simp [rank]
  · next h =>
    have : l.calls - s.sent = (l.calls - (s.sent + 1)) + 1 := by omega
    simp only [rank]
    rw [this, Nat.add_mul, Nat.one_mul]
    omega

/-- L5: an event that changes the state lowers the rank, however the model and the host answer. -/
theorem step_lowers_rank (l : Limits) (T : Nat) (s : State) (e : Event) (h : Good l s)
    (he : e.within T) (changed : (step l s e).1 ≠ s) :
    rank l T (step l s e).1 < rank l T s := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  revert changed
  unfold step complete
  split <;> (repeat' split) <;> intro changed
  all_goals first
    | exact absurd rfl changed
    | (refine Nat.lt_of_le_of_lt (rank_send l T _) ?_; simp_all [rank]; try omega)
    | (cases phase <;> simp_all [rank, finish, Event.within] <;> done)
    | (cases phase <;> cases output <;> simp_all [rank, finish, Event.within] <;> omega)

/-- The events in `es` that change the state, from `s`: the ones the turn accepts. -/
def accepted (l : Limits) (s : State) : List Event → Nat
  | [] => 0
  | e :: es => (if (step l s e).1 = s then 0 else 1) + accepted l (step l s e).1 es

theorem accepted_le_rank (l : Limits) (T : Nat) (es : List Event) (s : State) (h : Good l s)
    (he : ∀ e ∈ es, e.within T) : accepted l s es ≤ rank l T s := by
  induction es generalizing s with
  | nil => simp [accepted]
  | cons e es ih =>
    have hs := ih _ (good_step l s e h) (fun e' m => he e' (List.mem_cons_of_mem _ m))
    unfold accepted
    split
    · next same => rw [same] at hs ⊢; omega
    · next changed =>
      have := step_lowers_rank l T s e h (he e List.mem_cons_self) changed
      omega

/-- The chapter's bound, for every cap `M` and every `T`: however long the world keeps answering,
a turn accepts at most `1 + M * (T + 3) + 2` events. -/
theorem accepted_bounded (l : Limits) (T : Nat) (es : List Event) (he : ∀ e ∈ es, e.within T) :
    accepted l {} es ≤ 1 + l.calls * (T + 3) + 2 := by
  have := accepted_le_rank l T es {} (good_init l) he
  simpa [rank] using this

/-! ## Progress: a turn that accepts no answer has ended -/

/-- What the world can answer in each phase. A cancel or a yield is no answer. -/
def answers : Phase → List Event
  | .queued => [.start false false]
  | .calling => [.reply 0, .cut_off, .model_failed]
  | .holding => [.held false, .held true]
  | .stopping => [.stopped false, .stopped true]
  | .tools => [.tool_done]
  | _ => []

/-- The pending count is positive exactly while tools run, so the last result is never lost. -/
def Waiting (s : State) : Prop := s.phase = .tools → 0 < s.pending

theorem waiting_step (l : Limits) (s : State) (e : Event) (h : Waiting s) :
    Waiting (step l s e).1 := by
  unfold step complete sendNext finish Waiting at *
  split <;> (repeat' split) <;> simp_all <;> omega

/-- L5: in every active phase the world has an answer, and each answer changes the state. With
`accepted_bounded`, a turn whose world keeps answering ends. -/
theorem answer_moves (l : Limits) (s : State) (h : Waiting s) (e : Event)
    (he : e ∈ answers s.phase) : (step l s e).1 ≠ s := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  intro same
  have phases := congrArg State.phase same
  have pendings := congrArg State.pending same
  revert phases pendings
  cases phase <;> simp [answers] at he <;>
    first | (rcases he with rfl | rfl | rfl) | (rcases he with rfl | rfl) | (subst he)
  all_goals
    simp only [step, complete, sendNext, finish]
    (repeat' split) <;> simp_all [Waiting] <;> omega

/-! ## The laws of the loop -/

/-- L1: a terminal phase never changes. -/
theorem terminal_stays (l : Limits) (s : State) (e : Event) (h : s.phase.terminal = true) :
    (step l s e).1.phase = s.phase := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  cases phase <;> simp [Phase.terminal] at h <;> cases e <;> simp [step]

/-- L1, L2, L11: a turn that ended or yielded sends nothing, runs nothing, and reports no second
end. -/
theorem ended_is_quiet (l : Limits) (s : State) (e : Event)
    (h : s.phase.terminal = true ∨ s.phase = .yielded) : (step l s e).2 = {} := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  cases phase <;> simp [Phase.terminal] at h <;> cases e <;> simp [step]

theorem ended_run_is_quiet (l : Limits) (es : List Event) (s : State)
    (h : s.phase.terminal = true ∨ s.phase = .yielded) :
    (run l s es).phase = s.phase ∧ (run l s es).sent = s.sent := by
  induction es generalizing s with
  | nil => exact ⟨rfl, rfl⟩
  | cons e es ih =>
    have one : (step l s e).1.phase = s.phase ∧ (step l s e).1.sent = s.sent := by
      obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
      cases phase <;> simp [Phase.terminal] at h <;> cases e <;> simp [step]
    have rest := ih (step l s e).1 (by rw [one.1]; exact h)
    exact ⟨rest.1.trans one.1, rest.2.trans one.2⟩

/-- L3: a call goes out only when none is in flight and at most the last result was open, and it
leaves nothing pending. -/
theorem send_is_alone (l : Limits) (s : State) (e : Event) (h : Good l s)
    (sends : (step l s e).2.send = true) :
    s.phase ≠ .calling ∧ s.pending ≤ 1 ∧ (step l s e).1.phase = .calling ∧
      (step l s e).1.pending = 0 := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  revert sends
  unfold step complete sendNext finish
  split <;> (repeat' split) <;> simp_all <;> omega

/-- L6, L9: only an empty hold answer or a Stop hook answer completes a turn, and with Stop hooks
only the latter. -/
theorem completes_after_hold (l : Limits) (s : State) (e : Event) (h : s.phase ≠ .completed)
    (done : (step l s e).1.phase = .completed) :
    (s.phase = .holding ∧ e = .held false ∧ s.stop = false) ∨
      (s.phase = .stopping ∧ ∃ blocked, e = .stopped blocked) := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  revert done
  unfold step complete sendNext finish
  split <;> (repeat' split) <;> simp_all

/-- L7: with a valid structured output, a tool result never sends a call. -/
theorem output_holds (l : Limits) (s : State) (h : s.output = true) :
    (step l s .tool_done).2.send = false := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  cases phase <;> simp [step] <;> (repeat' split) <;> simp_all

/-- The enforcement messages that `es` sends, from `s`. -/
def enforcements (l : Limits) (s : State) : List Event → Nat
  | [] => 0
  | e :: es =>
    (if (step l s e).2.enforce then 1 else 0) + enforcements l (step l s e).1 es

theorem enforced_stays (l : Limits) (s : State) (e : Event) (h : Good l s)
    (was : s.enforced = true) :
    (step l s e).1.enforced = true ∧ (step l s e).2.enforce = false := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  unfold step complete sendNext finish
  split <;> (repeat' split) <;> simp_all

theorem enforce_marks (l : Limits) (s : State) (e : Event)
    (sent : (step l s e).2.enforce = true) : (step l s e).1.enforced = true := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  revert sent
  unfold step complete sendNext finish
  split <;> (repeat' split) <;> simp_all

theorem none_after_enforced (l : Limits) (es : List Event) (s : State) (h : Good l s)
    (was : s.enforced = true) : enforcements l s es = 0 := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih =>
    have next := enforced_stays l s e h was
    simp [enforcements, next.2, ih _ (good_step l s e h) next.1]

/-- L8: a run sends at most one enforcement message, whatever its length. -/
theorem one_enforcement (l : Limits) (es : List Event) (s : State) (h : Good l s) :
    enforcements l s es ≤ 1 := by
  induction es generalizing s with
  | nil => simp [enforcements]
  | cons e es ih =>
    unfold enforcements
    split
    · next sent =>
      rw [none_after_enforced l es _ (good_step l s e h) (enforce_marks l s e sent)]
      omega
    · have := ih _ (good_step l s e h)
      omega

/-- L4 and L10, for every run from the start: the calls and the continuations keep their caps. -/
theorem caps_hold (l : Limits) (es : List Event) :
    (run l {} es).sent ≤ l.calls ∧ (run l {} es).continues ≤ l.continues :=
  have h := good_run l es {} (good_init l)
  ⟨h.sent, h.continues⟩

/-- L11: a yield comes after the turn's first call, with no result pending. -/
theorem yields_quiet (l : Limits) (s : State) (h : Good l s) (first : s.phase ≠ .yielded)
    (e : Event) (yields : (step l s e).1.phase = .yielded) :
    s.phase = .calling ∧ 2 ≤ s.sent ∧ s.pending = 0 ∧ e = .yield := by
  obtain ⟨phase, pending, sent, reason, schema, output, enforced, stop, continues⟩ := s
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  revert yields
  unfold step complete sendNext finish
  split <;> (repeat' split) <;> simp_all <;> omega

/-! ## The executable model

`lean --run Turn.lean CASES` reads one case per line: the two limits, then the events. It prints
the plan and the state after each event, and `tests/labs/turn_model_lab.zig` compares them with
the Zig core's, as AWS compares Cedar's Rust with its Lean model. -/

def bit (b : Bool) : String := if b then "1" else "0"

def parseEvent (t : String) : Option Event :=
  match t with
  | "s00" => some (.start false false)
  | "s01" => some (.start false true)
  | "s10" => some (.start true false)
  | "s11" => some (.start true true)
  | "cut" => some .cut_off
  | "fail" => some .model_failed
  | "done" => some .tool_done
  | "output" => some .output
  | "held0" => some (.held false)
  | "held1" => some (.held true)
  | "stopped0" => some (.stopped false)
  | "stopped1" => some (.stopped true)
  | "cancel" => some .cancel
  | "yield" => some .yield
  | _ => (t.toNat?).map .reply

def render (s : State) (p : Plan) : String :=
  let phase := (reprStr s.phase).splitOn "." |>.getLast!
  let reason := (reprStr s.reason).splitOn "." |>.getLast!
  let flags := bit s.schema ++ bit s.output ++ bit s.enforced ++ bit s.stop
  let plan := bit p.send ++ bit p.hold ++ bit p.finished ++ bit p.enforce ++ bit p.stop ++
    bit p.yielded
  s!"{phase},{s.pending},{s.sent},{reason},{flags},{s.continues},{plan},{p.run_tools}"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some calls := (tokens[0]?).bind String.toNat? | return "bad limits"
  let some continues := (tokens[1]?).bind String.toNat? | return "bad limits"
  let l : Limits := { calls, continues }
  let mut s : State := {}
  let mut out := ""
  for token in tokens.drop 2 do
    let some event := parseEvent token | return s!"bad event {token}"
    let (next, plan) := step l s event
    s := next
    out := out ++ render s plan ++ " "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Turn.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
