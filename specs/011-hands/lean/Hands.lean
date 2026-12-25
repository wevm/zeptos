/-
The laws of remote hands for any number of calls, drops, restarts and deadlines, and for frames
read in any order. `Hands.tla` model-checks them with 2 calls and 2 faults.

`step` and `act` are those of `src/core/hands.zig`, rule for rule. `World` joins that ledger to a
hand and the frames between them. A drop loses every frame in flight, and a restart loses what the
hand held. The hand here answers a call it ran with something other than `NOT_RECEIVED` until the
ack, which `Memory.lean` proves of the real one for any bounds. `hands_are_honest` joins the laws:
a call runs at most once, and what the brain commits is what happened.
`tests/labs/hands_model_lab.zig` compares `step` and `act` with the Zig core.
-/

inductive Phase where
  | new | admitted | recording | recorded | sent | replied | stored | acked | unknown | done
  deriving DecidableEq, Repr

inductive Reply where
  | value | not_received
  deriving DecidableEq, Repr

inductive Outcome where
  | value | not_dispatched | unknown
  deriving DecidableEq, Repr

structure Call where
  phase : Phase := .new
  /-- The connection the request was recorded or resumed on. 0 names none. -/
  conn : Nat := 0
  /-- The hand runtime the request row names. -/
  runtime : Nat := 0
  reply : Option Reply := none
  deriving DecidableEq

/-- The brain's ledger. Call `x` has the request id `x + 1`. -/
structure State where
  calls : Nat → Call := fun _ => {}
  count : Nat
  conn : Nat := 0
  up : Bool := false
  runtime : Nat := 0

inductive Event where
  | admit (x : Nat)
  | connected (runtime : Nat)
  | dropped
  | recorded (x : Nat)
  | reply (id : Nat) (reply : Reply)
  | stored (x : Nat)
  | deadline (x : Nat)

inductive Plan where
  | none
  | record (x runtime : Nat)
  | send (x : Nat)
  | resume_call (x : Nat)
  | store (x : Nat) (reply : Reply)
  | ack (x : Nat)
  | commit (x : Nat) (outcome : Outcome)
  deriving DecidableEq

def State.set (s : State) (x : Nat) (c : Call) : State :=
  { s with calls := fun y => if y = x then c else s.calls y }

def step (s : State) : Event → State × Plan
  | .admit x =>
    let c := s.calls x
    if c.phase = .new then (s.set x { c with phase := .admitted }, .none) else (s, .none)
  | .connected runtime => ({ s with up := true, conn := s.conn + 1, runtime }, .none)
  | .dropped => ({ s with up := false }, .none)
  | .recorded x =>
    let c := s.calls x
    if c.phase = .recording then (s.set x { c with phase := .recorded }, .none) else (s, .none)
  | .reply id reply =>
    if id = 0 ∨ s.count < id then (s, .none)
    else
      let x := id - 1
      let c := s.calls x
      if c.phase ≠ .sent ∨ s.up = false then (s, .none)
      else (s.set x { c with phase := .replied, reply := some reply }, .store x reply)
  | .stored x =>
    let c := s.calls x
    if c.phase = .replied then (s.set x { c with phase := .stored }, .none) else (s, .none)
  | .deadline x =>
    let c := s.calls x
    if c.phase = .sent then (s.set x { c with phase := .unknown }, .none) else (s, .none)

/-- The brain's next move for call `x`. -/
def act (s : State) (x : Nat) : State × Plan :=
  let c := s.calls x
  match c.phase with
  | .admitted =>
    if s.up = false then (s, .none)
    else (s.set x { c with phase := .recording, conn := s.conn, runtime := s.runtime },
      .record x s.runtime)
  | .recorded =>
    if s.up = false then (s, .none)
    else if c.conn = s.conn then (s.set x { c with phase := .sent }, .send x)
    else if c.runtime ≠ s.runtime then
      (s.set x { c with phase := .unknown, conn := s.conn }, .none)
    else (s.set x { c with phase := .sent, conn := s.conn }, .resume_call x)
  | .sent =>
    if s.up = false then (s, .none)
    else if c.conn = s.conn then (s, .none)
    else if c.runtime ≠ s.runtime then
      (s.set x { c with phase := .unknown, conn := s.conn }, .none)
    else (s.set x { c with conn := s.conn }, .resume_call x)
  | .stored =>
    if s.up = false then (s, .none) else (s.set x { c with phase := .acked }, .ack x)
  | .acked =>
    (s.set x { c with phase := .done }, .commit x
      (match c.reply with
        | some .not_received => .not_dispatched
        | _ => .value))
  | .unknown => (s.set x { c with phase := .done }, .commit x .unknown)
  | _ => (s, .none)

/-! ## The ledger, a hand, and the frames between them -/

inductive Frame where
  | request (x : Nat)
  | resume (x : Nat)
  | ack (x : Nat)
  deriving DecidableEq

structure World where
  brain : State
  toHand : List Frame := []
  toBrain : List (Nat × Reply) := []
  /-- The hand's runtime, raised by each restart. -/
  runtime : Nat := 0
  /-- The calls that this runtime ran and whose ack it has not read. -/
  held : Nat → Bool := fun _ => false
  /-- How often each call ran, over all runtimes. -/
  ran : Nat → Nat := fun _ => 0
  /-- The calls whose deadline passed. -/
  late : Nat → Bool := fun _ => false
  /-- What the brain committed. -/
  outcomes : List (Nat × Outcome) := []

inductive Move where
  | admit (x : Nat)
  | recorded (x : Nat)
  | stored (x : Nat)
  | deadline (x : Nat)
  /-- The brain takes its next move for a call. -/
  | act (x : Nat)
  /-- The brain reads a frame, in any order. -/
  | reads (x : Nat) (reply : Reply)
  | connect
  | drop
  | restart
  /-- The hand reads a frame, in any order. -/
  | takes (f : Frame)
  /-- The hand sends the reply of a call it holds, at its end or again. -/
  | answers (x : Nat)

def post (toHand : List Frame) : Plan → List Frame
  | .send x => .request x :: toHand
  | .resume_call x => .resume x :: toHand
  | .ack x => .ack x :: toHand
  | _ => toHand

def commits (outcomes : List (Nat × Outcome)) : Plan → List (Nat × Outcome)
  | .commit x o => (x, o) :: outcomes
  | _ => outcomes

def change {β : Type} (f : Nat → β) (x : Nat) (v : β) : Nat → β := fun y => if y = x then v else f y

def World.step (w : World) : Move → World
  | .admit x => { w with brain := (_root_.step w.brain (.admit x)).1 }
  | .recorded x => { w with brain := (_root_.step w.brain (.recorded x)).1 }
  | .stored x => { w with brain := (_root_.step w.brain (.stored x)).1 }
  | .deadline x =>
    { w with
      brain := (_root_.step w.brain (.deadline x)).1
      late := if (w.brain.calls x).phase = .sent then change w.late x true else w.late }
  | .act x =>
    { w with
      brain := (act w.brain x).1
      toHand := post w.toHand (act w.brain x).2
      outcomes := commits w.outcomes (act w.brain x).2 }
  | .reads x reply =>
    if (x, reply) ∈ w.toBrain then
      { w with
        brain := (_root_.step w.brain (.reply (x + 1) reply)).1
        toBrain := w.toBrain.erase (x, reply) }
    else w
  | .connect =>
    if w.brain.up then w
    else { w with brain := (_root_.step w.brain (.connected w.runtime)).1, toHand := [], toBrain := [] }
  | .drop => { w with brain := (_root_.step w.brain .dropped).1, toHand := [], toBrain := [] }
  | .restart =>
    { w with
      brain := (_root_.step w.brain .dropped).1
      toHand := [], toBrain := []
      runtime := w.runtime + 1
      held := fun _ => false }
  | .takes f =>
    if f ∉ w.toHand then w
    else
      let w := { w with toHand := w.toHand.erase f }
      match f with
      | .request x =>
        if w.held x then w
        else { w with held := change w.held x true, ran := change w.ran x (w.ran x + 1) }
      | .resume x =>
        if w.held x then w else { w with toBrain := (x, .not_received) :: w.toBrain }
      | .ack x => { w with held := change w.held x false }
  | .answers x =>
    if w.held x = true ∧ w.brain.up = true then { w with toBrain := (x, .value) :: w.toBrain }
    else w

def World.run (w : World) (ms : List Move) : World := ms.foldl World.step w

/-! ## The invariant -/

/-- The request has not gone out. -/
def Phase.early : Phase → Bool
  | .new | .admitted | .recording | .recorded => true
  | _ => false

/-- The brain holds a reply. -/
def Phase.answered : Phase → Bool
  | .replied | .stored | .acked => true
  | _ => false

structure Line (w : World) : Prop where
  runtime : w.brain.runtime ≤ w.runtime
  live : w.brain.up = true → w.brain.runtime = w.runtime

/-- What holds of one call in every reachable world. -/
structure Fine (w : World) (x : Nat) : Prop where
  row : (w.brain.calls x).runtime ≤ w.brain.runtime
  early : (w.brain.calls x).phase.early = true → w.ran x = 0 ∧ w.toHand.count (.request x) = 0 ∧
    w.toHand.count (.resume x) = 0 ∧ (w.brain.calls x).reply = none ∧
      (x, .not_received) ∉ w.toBrain
  once : w.toHand.count (.request x) + w.ran x ≤ 1
  here : 0 < w.toHand.count (.request x) → (w.brain.calls x).conn = w.brain.conn ∧
    w.toHand.count (.resume x) = 0
  resumed : 0 < w.toHand.count (.resume x) → (w.brain.calls x).runtime = w.runtime
  holds : 0 < w.ran x → (w.brain.calls x).runtime = w.runtime → w.held x = true ∨
    0 < w.toHand.count (.ack x) ∨ (w.brain.calls x).phase = .acked ∨
      (w.brain.calls x).phase = .done
  held : w.held x = true → w.ran x = 1
  acks : 0 < w.toHand.count (.ack x) →
    (w.brain.calls x).phase = .acked ∨ (w.brain.calls x).phase = .done
  lost : (x, .not_received) ∈ w.toBrain → (w.brain.calls x).phase = .sent →
    w.ran x = 0 ∧ w.toHand.count (.request x) = 0
  value : (x, .value) ∈ w.toBrain → w.ran x = 1
  answered : (w.brain.calls x).phase.answered = true → (w.brain.calls x).reply ≠ none
  waits : (w.brain.calls x).phase = .sent ∨ (w.brain.calls x).phase = .unknown →
    (w.brain.calls x).reply = none
  missed : (w.brain.calls x).reply = some .not_received →
    w.ran x = 0 ∧ w.toHand.count (.request x) = 0
  told : (w.brain.calls x).reply = some .value → w.ran x = 1
  unknown : (w.brain.calls x).phase = .unknown ∨
      ((w.brain.calls x).phase = .done ∧ (w.brain.calls x).reply = none) →
    w.late x = true ∨ (w.brain.calls x).runtime < w.runtime

theorem line_step {w : World} (h : Line w) (m : Move) : Line (w.step m) := by
  obtain ⟨a, b⟩ := h
  cases m <;> simp only [World.step, step, act] <;> (repeat' split) <;>
    constructor <;> simp_all [State.set] <;> omega

theorem count_erase {f g : Frame} {l : List Frame} (_h : f ∈ l) :
    (l.erase f).count g = l.count g - if f = g then 1 else 0 := by
  by_cases e : f = g
  · subst e; simp [List.count_erase_self]
  · rw [List.count_erase_of_ne (fun c => e c.symm)]; simp [e]

/-- The rows, the steps and the deadlines of the ledger. -/
theorem fine_brain {w : World} {x : Nat} (h : Fine w x) (m : Move)
    (which : match m with
      | .admit _ | .recorded _ | .stored _ | .deadline _ => True
      | _ => False) : Fine (w.step m) x := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15⟩ := h
  cases m <;> simp only at which <;> simp only [World.step, step] <;> split <;> constructor <;>
    grind [State.set, Phase.early, Phase.answered, change]

theorem fine_act {w : World} (l : Line w) {x : Nat} (h : Fine w x) (y : Nat) :
    Fine (w.step (.act y)) x := by
  have ⟨le, up⟩ := l
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15⟩ := h
  simp only [World.step, act]
  split <;> (repeat' split) <;> constructor <;>
    grind [State.set, Phase.early, Phase.answered, post]

theorem fine_reads {w : World} {x : Nat} (h : Fine w x) (y : Nat) (reply : Reply) :
    Fine (w.step (.reads y reply)) x := by
  have sub : ∀ r, (x, r) ∈ w.toBrain.erase (y, reply) → (x, r) ∈ w.toBrain :=
    fun r c => List.mem_of_mem_erase c
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15⟩ := h
  simp only [World.step, step, Nat.add_sub_cancel]
  (repeat' split) <;> constructor <;> cases reply <;>
    grind [State.set, Phase.early, Phase.answered]

theorem fine_wire {w : World} (l : Line w) {x : Nat} (h : Fine w x) (m : Move)
    (which : match m with
      | .connect | .drop | .restart | .answers _ => True
      | _ => False) : Fine (w.step m) x := by
  have ⟨le, up⟩ := l
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15⟩ := h
  cases m <;> simp only at which <;> simp only [World.step, step] <;> (repeat' split) <;>
    constructor <;> grind

theorem fine_takes {w : World} (l : Line w) {x : Nat} (h : Fine w x) (f : Frame) :
    Fine (w.step (.takes f)) x := by
  have ⟨le, up⟩ := l
  simp only [World.step]
  split
  · exact h
  · next there =>
    have there : f ∈ w.toHand := Classical.byContradiction there
    have some : 0 < w.toHand.count f := List.count_pos_iff.2 there
    have less := fun g => count_erase (g := g) there
    obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15⟩ := h
    cases f <;> simp only <;> (try split) <;> constructor <;> grind [change]

theorem fine_step {w : World} (l : Line w) {x : Nat} (h : Fine w x) (m : Move) :
    Fine (w.step m) x := by
  cases m with
  | act y => exact fine_act l h y
  | reads y reply => exact fine_reads h y reply
  | takes f => exact fine_takes l h f
  | _ => first
    | exact fine_brain h _ trivial
    | exact fine_wire l h _ trivial

/-! ## The laws -/

/-- A ledger of `count` calls that no hand has seen. -/
def begin (count : Nat) : World := { brain := { count } }

theorem start_is_fine (count : Nat) : Line (begin count) ∧ ∀ x, Fine (begin count) x := by
  refine ⟨⟨by simp [begin], by simp [begin]⟩, fun x => ?_⟩
  constructor <;> simp [begin, Phase.answered]

theorem run_is_fine (ms : List Move) {w : World} (l : Line w) (h : ∀ x, Fine w x) :
    Line (w.run ms) ∧ ∀ x, Fine (w.run ms) x := by
  induction ms generalizing w with
  | nil => exact ⟨l, h⟩
  | cons m ms ih => exact ih (line_step l m) fun x => fine_step l (h x) m

/-- What a committed outcome claims about the hand. -/
def Honest (w : World) (x : Nat) : Outcome → Prop
  | .value => w.ran x = 1
  | .not_dispatched => w.ran x = 0 ∧ w.toHand.count (.request x) = 0 ∧
      (w.brain.calls x).phase = .done
  | .unknown => w.late x = true ∨ (w.brain.calls x).runtime < w.runtime

/-- A claim that holds goes on holding: no later drop, restart or late frame refutes it. -/
theorem honest_stays {w : World} (l : Line w) {x : Nat} (h : Fine w x) (m : Move) {o : Outcome}
    (done : (w.brain.calls x).phase = .done) (claim : Honest w x o) :
    Honest (w.step m) x o ∧ ((w.step m).brain.calls x).phase = .done := by
  have next := fine_step l h m
  have keep : ((w.step m).brain.calls x).phase = .done ∧
      ((w.step m).brain.calls x).runtime = (w.brain.calls x).runtime ∧
        w.runtime ≤ (w.step m).runtime ∧ (w.late x = true → (w.step m).late x = true) ∧
          w.ran x ≤ (w.step m).ran x ∧ (w.toHand.count (.request x) = 0 →
            (w.step m).ran x = w.ran x ∧ (w.step m).toHand.count (.request x) = 0) := by
    cases m with
    | takes f =>
      simp only [World.step]
      split
      · grind
      · next there =>
        have there : f ∈ w.toHand := Classical.byContradiction there
        have some : 0 < w.toHand.count f := List.count_pos_iff.2 there
        have less := fun g => count_erase (g := g) there
        cases f <;> simp only <;> (try split) <;> grind [change]
    | _ =>
      simp only [World.step, step, act] <;> (repeat' split) <;>
        grind [State.set, change, post]
  have once := next.once
  refine ⟨?_, keep.1⟩
  cases o <;> simp only [Honest] at claim ⊢ <;> grind

/-- H2 and H3 for every run: a call runs at most once, whatever drops and restarts, and each
outcome that the brain committed is what happened, then and ever after. `not dispatched` stands
only for a call that never ran, and `unknown` only for one that lost its runtime or its time. -/
theorem hands_are_honest (count : Nat) (ms : List Move) :
    let w := (begin count).run ms
    (∀ x, w.ran x ≤ 1) ∧ ∀ e ∈ w.outcomes, Honest w e.1 e.2 := by
  have go : ∀ (ms : List Move) (w : World), Line w → (∀ x, Fine w x) →
      (∀ e ∈ w.outcomes, Honest w e.1 e.2 ∧ (w.brain.calls e.1).phase = .done) →
        ∀ e ∈ (w.run ms).outcomes, Honest (w.run ms) e.1 e.2 := by
    intro ms
    induction ms with
    | nil => intro w _ _ h e he; exact (h e he).1
    | cons m ms ih =>
      intro w l f h
      refine ih _ (line_step l m) (fun x => fine_step l (f x) m) ?_
      intro e he
      by_cases old : e ∈ w.outcomes
      · exact honest_stays l (f _) m (h e old).2 (h e old).1
      · -- The step committed it, from the phase it left.
        cases m with
        | act y =>
          have fy := f y
          have ⟨le, up⟩ := l
          obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15⟩ := fy
          have told : (w.brain.calls y).phase = .acked →
              (w.brain.calls y).reply ≠ some .not_received → w.ran y = 1 := by
            intro p other
            cases r : (w.brain.calls y).reply with
            | none => exact absurd r (h11 (by rw [p]; rfl))
            | some r' => cases r' <;> simp_all
          revert he
          simp only [World.step, act]
          split <;> (repeat' split) <;>
            grind [State.set, commits, post, Honest, Phase.answered]
        | _ =>
          exfalso; revert he
          simp only [World.step] <;> (repeat' split) <;> grind
  have start := start_is_fine count
  exact ⟨fun x => by have := ((run_is_fine ms start.1 start.2).2 x).once; omega,
    go ms _ start.1 start.2 (by simp [begin])⟩

/-- H9: a reply is stored only for the call whose request id it names, and leaves the others. -/
theorem reply_is_routed {s : State} {id x : Nat} {reply r : Reply}
    (stores : (step s (.reply id reply)).2 = .store x r) :
    id = x + 1 ∧ r = reply ∧ x < s.count ∧ (s.calls x).phase = .sent ∧
      ∀ y, y ≠ x → (step s (.reply id reply)).1.calls y = s.calls y := by
  revert stores
  simp only [step]
  (repeat' split) <;> grind [State.set]

/-- H4 and H5: the request goes out only from its stored row and on that row's connection, and the
ack only from the reply's stored row. -/
theorem frames_follow_rows {s : State} {x : Nat} :
    ((act s x).2 = .send x → (s.calls x).phase = .recorded ∧ (s.calls x).conn = s.conn) ∧
      ((act s x).2 = .resume_call x → (s.calls x).runtime = s.runtime) ∧
        ((act s x).2 = .ack x → (s.calls x).phase = .stored) := by
  simp only [act]
  split <;> (repeat' split) <;> grind

/-- H6: each call ends once. -/
theorem one_outcome (count : Nat) (ms : List Move) :
    (((begin count).run ms).outcomes.map (·.1)).Nodup := by
  have go : ∀ (ms : List Move) (w : World), (w.outcomes.map (·.1)).Nodup →
      (∀ x ∈ w.outcomes.map (·.1), (w.brain.calls x).phase = .done) →
        ((w.run ms).outcomes.map (·.1)).Nodup := by
    intro ms
    induction ms with
    | nil => intro w h _; exact h
    | cons m ms ih =>
      intro w h ended
      have next : ((w.step m).outcomes.map (·.1)).Nodup ∧
          ∀ x ∈ (w.step m).outcomes.map (·.1), ((w.step m).brain.calls x).phase = .done := by
        cases m with
        | act y =>
          simp only [World.step, act]
          split <;> (repeat' split) <;> grind [State.set, commits]
        | _ =>
          simp only [World.step, step] <;> (repeat' split) <;> grind [State.set]
      exact ih _ next.1 next.2
  exact go ms _ (by simp [begin]) (by simp [begin])

/-! ## H6: a call always has a next move -/

/-- A sent call on the live connection has a frame on its way or a hand that holds it. -/
structure Owed (w : World) (x : Nat) : Prop where
  conn : (w.brain.calls x).conn ≤ w.brain.conn
  owed : (w.brain.calls x).phase = .sent → w.brain.up = true →
    (w.brain.calls x).conn = w.brain.conn → 0 < w.toHand.count (.request x) ∨
      0 < w.toHand.count (.resume x) ∨ w.held x = true ∨ ∃ r, (x, r) ∈ w.toBrain

theorem owed_step {w : World} {x : Nat} (inside : x < w.brain.count) (f : Fine w x)
    (h : Owed w x) (m : Move) : Owed (w.step m) x ∧ x < (w.step m).brain.count := by
  have acks := f.acks
  obtain ⟨h1, h2⟩ := h
  cases m with
  | reads y reply =>
    have other : ∀ r, (x, r) ≠ (y, reply) → (x, r) ∈ w.toBrain →
        (x, r) ∈ w.toBrain.erase (y, reply) := fun r ne c => (List.mem_erase_of_ne ne).2 c
    simp only [World.step, step, Nat.add_sub_cancel]
    (repeat' split) <;> refine ⟨⟨?_, ?_⟩, ?_⟩ <;> grind [State.set]
  | takes f =>
    simp only [World.step]
    split
    · exact ⟨⟨h1, h2⟩, inside⟩
    · next there =>
      have there : f ∈ w.toHand := Classical.byContradiction there
      have some : 0 < w.toHand.count f := List.count_pos_iff.2 there
      have less := fun g => count_erase (g := g) there
      cases f <;> simp only <;> (try split) <;> refine ⟨⟨?_, ?_⟩, ?_⟩ <;> grind [change]
  | _ =>
    simp only [World.step, step, act] <;> (repeat' split) <;> refine ⟨⟨?_, ?_⟩, ?_⟩ <;>
      grind [State.set, post]

/-- What is left of a call. A sent call whose connection dropped has one step more. -/
def rank (s : State) (x : Nat) : Nat :=
  match (s.calls x).phase with
  | .new => 9
  | .admitted => 8
  | .recording => 7
  | .recorded => 6
  | .sent => if (s.calls x).conn = s.conn then 4 else 5
  | .replied => 3
  | .stored => 2
  | .acked | .unknown => 1
  | .done => 0

/-- What a sent call waits for: its frames on the way to the hand, then the hand. -/
def ahead (w : World) (x : Nat) : Nat :=
  if (x, .value) ∈ w.toBrain ∨ (x, .not_received) ∈ w.toBrain then 0
  else w.toHand.count (.request x) + w.toHand.count (.resume x) + 1

/-- H6: on a live connection, some move brings every call that has not ended closer to its end,
and that move is the brain's own or the hand's, never a deadline or a fault. -/
theorem call_moves {w : World} {x : Nat} (inside : x < w.brain.count) (o : Owed w x)
    (up : w.brain.up = true) (open_ : (w.brain.calls x).phase ≠ .done) :
    ∃ m, (∀ y, m ≠ .deadline y) ∧ m ≠ .drop ∧ m ≠ .restart ∧
      (rank (w.step m).brain x < rank w.brain x ∨
        rank (w.step m).brain x = rank w.brain x ∧ ahead (w.step m) x < ahead w x) := by
  cases p : (w.brain.calls x).phase with
  | new => exact ⟨.admit x, by simp [World.step, step, p, rank, State.set]⟩
  | admitted => exact ⟨.act x, by simp [World.step, act, p, up, rank, State.set]⟩
  | recording => exact ⟨.recorded x, by simp [World.step, step, p, rank, State.set]⟩
  | recorded =>
    refine ⟨.act x, by simp, by simp, by simp, Or.inl ?_⟩
    simp only [World.step, act, p, up]
    (repeat' split) <;> simp_all [rank, State.set]
  | replied => exact ⟨.stored x, by simp [World.step, step, p, rank, State.set]⟩
  | stored => exact ⟨.act x, by simp [World.step, act, p, up, rank, State.set]⟩
  | acked | unknown => exact ⟨.act x, by simp [World.step, act, p, rank, State.set]⟩
  | done => exact absurd p open_
  | sent =>
    by_cases conn : (w.brain.calls x).conn = w.brain.conn
    · by_cases got : ∃ r, (x, r) ∈ w.toBrain
      · obtain ⟨r, got⟩ := got
        refine ⟨.reads x r, by simp, by simp, by simp, Or.inl ?_⟩
        have fits : ¬ w.brain.count < x + 1 := by omega
        have before : rank w.brain x = 4 := by simp only [rank, p, conn, ite_true]
        rw [before]
        simp [World.step, step, got, fits, p, up, rank, State.set]
      · have none : ahead w x =
            w.toHand.count (.request x) + w.toHand.count (.resume x) + 1 := by
          simp only [ahead]; rw [ite_eq_right]
          rintro (c | c) <;> exact got ⟨_, c⟩
        have take : ∀ f, 0 < w.toHand.count f → f = .request x ∨ f = .resume x →
            rank (w.step (.takes f)).brain x = rank w.brain x ∧
              ahead (w.step (.takes f)) x < ahead w x := by
          intro f some which
          have there := List.count_pos_iff.1 some
          have less := fun g => count_erase (g := g) there
          rw [none]
          rcases which with rfl | rfl <;> simp only [World.step, there] <;>
            grind [ahead, change]
        rcases o.owed p up conn with some | some | held | reply
        · exact ⟨_, by simp, by simp, by simp, Or.inr (take _ some (Or.inl rfl))⟩
        · exact ⟨_, by simp, by simp, by simp, Or.inr (take _ some (Or.inr rfl))⟩
        · refine ⟨.answers x, by simp, by simp, by simp, Or.inr ?_⟩
          rw [none]
          simp [World.step, held, up, ahead]
        · exact absurd reply got
    · refine ⟨.act x, by simp, by simp, by simp, Or.inl ?_⟩
      simp only [World.step, act, p, up]
      (repeat' split) <;> simp_all [rank, State.set]

/-- H6: only a new connection sets a call back, and then by one step. -/
theorem rank_falls (w : World) (x : Nat) (m : Move) :
    rank (w.step m).brain x ≤ rank w.brain x + if m matches .connect then 1 else 0 := by
  cases m <;> simp only [World.step, step, act] <;> (repeat' split) <;>
    grind [rank, State.set]

/-- H6 for every run: a call of the ledger is always owed a move while the hand is connected. -/
theorem calls_never_stick (count : Nat) (ms : List Move) {x : Nat} (inside : x < count) :
    let w := (begin count).run ms
    w.brain.up = true → (w.brain.calls x).phase ≠ .done →
      ∃ m, (∀ y, m ≠ .deadline y) ∧ m ≠ .drop ∧ m ≠ .restart ∧
        (rank (w.step m).brain x < rank w.brain x ∨
          rank (w.step m).brain x = rank w.brain x ∧ ahead (w.step m) x < ahead w x) := by
  have go : ∀ (ms : List Move) (w : World), Line w → Fine w x → Owed w x → x < w.brain.count →
      Owed (w.run ms) x ∧ x < (w.run ms).brain.count := by
    intro ms
    induction ms with
    | nil => intro w _ _ o i; exact ⟨o, i⟩
    | cons m ms ih =>
      intro w l f o i
      have next := owed_step i f o m
      exact ih _ (line_step l m) (fine_step l f m) next.1 next.2
  have start := start_is_fine count
  have ⟨o, i⟩ := go ms (begin count) start.1 (start.2 x) ⟨by simp [begin], by simp [begin]⟩ inside
  exact fun up open_ => call_moves i o up open_

/-! ## The executable model

`lean --run Hands.lean CASES` reads one case per line: the number of calls, then the events and
the moves. It prints each plan and the call it concerns, and `tests/labs/hands_model_lab.zig`
compares them with the Zig core's. -/

def last {α : Type} [Repr α] (x : α) : String := (reprStr x).splitOn "." |>.getLast!

def renderPlan : Plan → String
  | .none => "none"
  | .record x runtime => s!"record {x} {runtime}"
  | .send x => s!"send {x}"
  | .resume_call x => s!"resume_call {x}"
  | .store x reply => s!"store {x} {last reply}"
  | .ack x => s!"ack {x}"
  | .commit x outcome => s!"commit {x} {last outcome}"

def renderState (s : State) : String :=
  let call (c : Call) : String :=
    let reply := match c.reply with
      | none => "-"
      | some r => last r
    s!" {last c.phase},{c.conn},{c.runtime},{reply}"
  String.join ((List.range s.count).map fun x => call (s.calls x)) ++
    s!" {s.conn} {if s.up then 1 else 0} {s.runtime}"

def answerToken (s : State) (token : String) : Option (State × Plan) := do
  let parts := token.splitOn ","
  let nat (i : Nat) : Option Nat := (parts[i]?).bind String.toNat?
  match parts[0]? with
  | some "admit" => return step s (.admit (← nat 1))
  | some "connected" => return step s (.connected (← nat 1))
  | some "dropped" => return step s .dropped
  | some "recorded" => return step s (.recorded (← nat 1))
  | some "value" => return step s (.reply (← nat 1) .value)
  | some "lost" => return step s (.reply (← nat 1) .not_received)
  | some "stored" => return step s (.stored (← nat 1))
  | some "deadline" => return step s (.deadline (← nat 1))
  | some "act" => return act s (← nat 1)
  | _ => none

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some count := (tokens[0]?).bind String.toNat? | return "bad count"
  let mut s : State := { count }
  let mut out := ""
  for token in tokens.drop 1 do
    let some (next, plan) := answerToken s token | return s!"bad event {token}"
    -- The same calls, read once from an array instead of through a chain of changes.
    let calls := (List.range count).toArray.map next.calls
    s := { next with calls := fun x => calls.getD x {} }
    out := out ++ renderPlan plan ++ renderState s ++ ";"
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Hands.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
