/-
The tool calls of one reply, for every number of calls and every order of answers. `Tools.tla`
model-checks the laws with at most 5 calls in a reply. This file proves them with no bound, in core
Lean with no library.

`step` is `step` of `src/core/tools.zig`, rule for rule. `Good` is the invariant that every
reachable reply keeps: calls before the batch are done, calls after it wait, and an open reply has
an open call in its batch. The laws follow from it and from two counters that only fall: the
permits and the runs that a call has left. `rank` bounds the events that a reply can still accept
by `1 + 2 * n` for `n` calls (`accepted_bounded`). `tests/labs/tools_model_lab.zig` compares `step`
here with the Zig code.
-/

inductive Phase where
  | waiting | permitting | running | done
  deriving DecidableEq, Repr

inductive Outcome where
  | none | ok | failed | denied | interrupted
  deriving DecidableEq, Repr

structure Call where
  gated : Bool
  safe : Bool := false
  phase : Phase := .waiting
  outcome : Outcome := .none
  deriving DecidableEq

/-- The reply. Its batch is the calls from `lo` up to `hi`, `batch_start` and `batch_end`. -/
structure State where
  calls : List Call
  parallel : Bool
  started : Bool := false
  cancelled : Bool := false
  finished : Bool := false
  lo : Nat := 0
  hi : Nat := 0
  deriving DecidableEq

inductive Event where
  | start
  | permitted (index : Nat) (allowed : Bool)
  | ran (index : Nat) (ok : Bool)
  | cancel
  deriving DecidableEq

structure Plan where
  lo : Nat := 0
  hi : Nat := 0
  run : Option Nat := none
  finished : Bool := false
  deriving DecidableEq

/-- A call leaves `waiting`: a gated one asks for its permit, and any other runs. -/
def admit (c : Call) : Call :=
  { c with phase := if c.gated then .permitting else .running }

def interrupt (c : Call) : Call :=
  if c.phase = .done then c else { c with phase := .done, outcome := .interrupted }

/-- How many calls at the head of `calls` only read. -/
def safeRun : List Call → Nat
  | [] => 0
  | c :: rest => if c.safe then safeRun rest + 1 else 0

/-- Where the next batch ends: at the reply's end with `parallel` on. Else it is a run of safe calls,
or one call alone. -/
def nextEnd (s : State) : Nat :=
  if s.parallel then s.calls.length else s.hi + max 1 (safeRun (s.calls.drop s.hi))

def nextBatch (s : State) : State × Plan :=
  if s.hi = s.calls.length then ({ s with finished := true }, { finished := true })
  else
    let hi := nextEnd s
    let calls := s.calls.mapIdx fun i c => if s.hi ≤ i ∧ i < hi then admit c else c
    ({ s with calls, lo := s.hi, hi }, { lo := s.hi, hi })

def afterDone (s : State) : State × Plan :=
  if ((s.calls.take s.hi).drop s.lo).all (·.phase = .done) then nextBatch s else (s, {})

/-- Call `i` is done with `outcome`. -/
def settle (s : State) (i : Nat) (c : Call) (outcome : Outcome) : State × Plan :=
  afterDone { s with calls := s.calls.set i { c with phase := .done, outcome } }

def step (s : State) (e : Event) : State × Plan :=
  if s.finished then (s, {})
  else match e with
    | .start => if s.started then (s, {}) else nextBatch { s with started := true }
    | .permitted i allowed =>
      match s.calls[i]? with
      | none => (s, {})
      | some c =>
        if c.phase ≠ .permitting then (s, {})
        else if allowed then
          ({ s with calls := s.calls.set i { c with phase := .running } }, { run := some i })
        else settle s i c .denied
    | .ran i ok =>
      match s.calls[i]? with
      | none => (s, {})
      | some c =>
        if c.phase ≠ .running then (s, {})
        else settle s i c (if ok then .ok else .failed)
    | .cancel =>
      ({ s with calls := s.calls.map interrupt, cancelled := true, finished := true },
        { finished := true })

/-- The state after `es`, from `s`. -/
def run (s : State) : List Event → State
  | [] => s
  | e :: es => run (step s e).1 es

/-- A reply before its first event: `init` of the Zig code. -/
def Fresh (s : State) : Prop :=
  0 < s.calls.length ∧ s.started = false ∧ s.cancelled = false ∧ s.finished = false ∧
    s.lo = 0 ∧ s.hi = 0 ∧ ∀ (i : Nat) (c : Call), s.calls[i]? = some c → c.phase = .waiting ∧ c.outcome = .none

/-! ## The invariant every reachable reply keeps -/

/-- The parts of the invariant that hold between a report and the next batch. -/
structure Shape (s : State) : Prop where
  low : s.lo ≤ s.hi
  high : s.hi ≤ s.calls.length
  before : ∀ (i : Nat) (c : Call), s.calls[i]? = some c → i < s.lo → c.phase = .done
  inside : ∀ (i : Nat) (c : Call), s.calls[i]? = some c → s.lo ≤ i → i < s.hi → c.phase ≠ .waiting
  after : ∀ (i : Nat) (c : Call), s.calls[i]? = some c → s.hi ≤ i → c.phase = .waiting
  alone : s.parallel = false → ∀ (i : Nat) (c : Call), s.calls[i]? = some c → s.lo ≤ i → i < s.hi →
    c.safe = false → s.hi ≤ s.lo + 1
  outcome : ∀ (i : Nat) (c : Call), s.calls[i]? = some c → (c.outcome ≠ .none ↔ c.phase = .done)

structure Good (s : State) : Prop where
  calls : 0 < s.calls.length
  shape : s.finished = false → Shape s
  unstarted : s.started = false → s.finished = false → s.hi = 0
  active : s.started = true → s.finished = false →
    ∃ (i : Nat) (c : Call), s.lo ≤ i ∧ i < s.hi ∧ s.calls[i]? = some c ∧ c.phase ≠ .done
  ended : s.finished = true →
    ∀ (i : Nat) (c : Call), s.calls[i]? = some c → c.phase = .done ∧ c.outcome ≠ .none

theorem good_fresh (s : State) (h : Fresh s) : Good s := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  refine ⟨h1, fun _ => ?_, fun _ _ => h6, ?_, ?_⟩
  · constructor
    · omega
    · omega
    · intro i c _ hi; omega
    · intro i c _ _ hi; omega
    · intro i c hc _; exact (h7 i c hc).1
    · intro _ i c _ _ hi; omega
    · intro i c hc; simp [h7 i c hc]
  · simp [h2]
  · simp [h4]

/-- Every call of the batch is done exactly when the test in `afterDone` says so. -/
theorem batch_done (s : State) :
    ((s.calls.take s.hi).drop s.lo).all (·.phase = .done) = true ↔
      ∀ (i : Nat) (c : Call), s.lo ≤ i → i < s.hi → s.calls[i]? = some c → c.phase = .done := by
  simp only [List.all_eq_true, decide_eq_true_eq]
  constructor
  · intro h i c lo hi hc
    apply h
    rw [List.mem_iff_getElem?]
    refine ⟨i - s.lo, ?_⟩
    rw [List.getElem?_drop, List.getElem?_take]
    have : s.lo + (i - s.lo) = i := by omega
    simp [this, hi, hc]
  · intro h c hc
    rw [List.mem_iff_getElem?] at hc
    obtain ⟨k, hk⟩ := hc
    rw [List.getElem?_drop, List.getElem?_take] at hk
    split at hk
    · next hi => exact h (s.lo + k) c (by omega) hi hk
    · cases hk

theorem admit_phase (c : Call) : (admit c).phase ≠ .waiting ∧ (admit c).phase ≠ .done ∧
    (admit c).outcome = c.outcome ∧ (admit c).gated = c.gated := by
  unfold admit; cases c.gated <;> simp

theorem safe_run_length (l : List Call) : safeRun l ≤ l.length := by
  induction l with
  | nil => simp [safeRun]
  | cons x xs ih => unfold safeRun; split <;> simp <;> omega

/-- Every call of a safe run is safe. -/
theorem safe_run_safe (l : List Call) (k : Nat) (c : Call) (hc : l[k]? = some c)
    (lt : k < safeRun l) : c.safe = true := by
  induction l generalizing k with
  | nil => simp at hc
  | cons x xs ih =>
    unfold safeRun at lt
    split at lt
    · next safe =>
      cases k with
      | zero => simp at hc; exact hc ▸ safe
      | succ k => exact ih k (by simpa using hc) (by omega)
    · omega

/-- The next batch holds at least one call and none past the reply. -/
theorem next_end_bounds (s : State) (more : s.hi < s.calls.length) :
    s.hi < nextEnd s ∧ nextEnd s ≤ s.calls.length := by
  have := safe_run_length (s.calls.drop s.hi)
  simp at this
  unfold nextEnd
  split <;> omega

/-- The next batch, from a shape whose batch is done, keeps the invariant. -/
theorem good_next (s : State) (h : Shape s) (n : 0 < s.calls.length) (st : s.started = true)
    (open_ : s.finished = false)
    (d : ∀ (i : Nat) (c : Call), s.lo ≤ i → i < s.hi → s.calls[i]? = some c → c.phase = .done) :
    Good (nextBatch s).1 := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  have done : ∀ (i : Nat) (c : Call), s.calls[i]? = some c → i < s.hi → c.phase = .done := by
    intro i c hc hi
    by_cases lo : s.lo ≤ i
    · exact d i c lo hi hc
    · exact h3 i c hc (by omega)
  unfold nextBatch
  split
  · next all =>
    refine ⟨n, by simp, by simp [st], by simp, ?_⟩
    intro _ i c hc
    have len := (List.getElem?_eq_some_iff.mp hc).1
    have p := done i c hc (by simp at len; omega)
    exact ⟨p, (h7 i c hc).mpr p⟩
  · next more =>
    have room := next_end_bounds s (by omega)
    generalize hnew : nextEnd s = new at room ⊢
    refine ⟨by simpa using n, fun _ => ?_, by simp [st], ?_, ?_⟩
    · constructor
      · simp; omega
      · simp; omega
      · intro i c hc lo
        simp only [List.getElem?_mapIdx, Option.map_eq_some_iff] at hc
        obtain ⟨c', hc', rfl⟩ := hc
        have : ¬(s.hi ≤ i ∧ i < new) := by simp at lo; omega
        rw [ite_eq_right this]
        exact done i c' hc' lo
      · intro i c hc lo hi
        simp only [List.getElem?_mapIdx, Option.map_eq_some_iff] at hc
        obtain ⟨c', hc', rfl⟩ := hc
        rw [ite_eq_left ⟨lo, hi⟩]
        exact (admit_phase c').1
      · intro i c hc hi
        simp only [List.getElem?_mapIdx, Option.map_eq_some_iff] at hc
        obtain ⟨c', hc', rfl⟩ := hc
        have : ¬(s.hi ≤ i ∧ i < new) := by simp at hi; omega
        rw [ite_eq_right this]
        exact h5 i c' hc' (by simp at hi; omega)
      · intro p i c hc lo hi unsafe_
        simp only [List.getElem?_mapIdx, Option.map_eq_some_iff] at hc
        obtain ⟨c', hc', rfl⟩ := hc
        rw [ite_eq_left ⟨lo, hi⟩] at unsafe_
        simp at p lo hi
        simp [nextEnd, p] at hnew
        have safe := safe_run_safe (s.calls.drop s.hi) (i - s.hi) c'
          (by rw [List.getElem?_drop]; have : s.hi + (i - s.hi) = i := by omega
              rw [this]; exact hc')
        have : ¬(i - s.hi < safeRun (s.calls.drop s.hi)) := by
          intro lt
          have := safe lt
          simp [admit, this] at unsafe_
        simp; omega
      · intro i c hc
        simp only [List.getElem?_mapIdx, Option.map_eq_some_iff] at hc
        obtain ⟨c', hc', rfl⟩ := hc
        split
        · next inside =>
          have w := h5 i c' hc' inside.1
          have o := h7 i c' hc'
          have a := admit_phase c'
          simp [a, w] at o ⊢
          exact o
        · exact h7 i c' hc'
    · intro _ _
      obtain ⟨c, hc⟩ : ∃ c : Call, s.calls[s.hi]? = some c :=
        ⟨s.calls[s.hi]'(by omega), List.getElem?_eq_getElem (by omega)⟩
      refine ⟨s.hi, admit c, by simp, by simp; omega, ?_, (admit_phase c).2.1⟩
      simp [List.getElem?_mapIdx, hc]
      omega
    · intro f; simp [open_] at f

/-- A call that asks or runs lies in the batch of a started reply. -/
theorem open_in_batch (s : State) (h : Good s) (fin : s.finished = false) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) (w : c.phase ≠ .waiting) (d : c.phase ≠ .done) :
    s.lo ≤ i ∧ i < s.hi ∧ s.started = true := by
  have sh := h.shape fin
  have hi : i < s.hi := by
    by_cases lt : i < s.hi
    · exact lt
    · exact absurd (sh.after i c hc (by omega)) w
  have lo : s.lo ≤ i := by
    by_cases le : s.lo ≤ i
    · exact le
    · exact absurd (sh.before i c hc (by omega)) d
  refine ⟨lo, hi, ?_⟩
  cases st : s.started
  · have := h.unstarted st fin; omega
  · rfl

/-- One call of the batch changes phase, and the shape stays. -/
theorem shape_set (s : State) (h : Shape s) (i : Nat) (c : Call) (lo : s.lo ≤ i) (hi : i < s.hi)
    (w : c.phase ≠ .waiting) (o : c.outcome ≠ .none ↔ c.phase = .done)
    (kept : ∃ d : Call, s.calls[i]? = some d ∧ d.safe = c.safe) :
    Shape { s with calls := s.calls.set i c } := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  constructor
  · exact h1
  · simpa using h2
  · intro j d hd lt
    simp only [List.getElem?_set] at hd
    have : i ≠ j := by simp at lt; omega
    simp [this] at hd
    exact h3 j d hd lt
  · intro j d hd a b
    simp only [List.getElem?_set] at hd
    split at hd
    · split at hd
      · cases hd; exact w
      · cases hd
    · exact h4 j d hd a b
  · intro j d hd le
    simp only [List.getElem?_set] at hd
    have : i ≠ j := by simp at le; omega
    simp [this] at hd
    exact h5 j d hd le
  · intro p j d hd a b unsafe_
    simp only [List.getElem?_set] at hd
    split at hd
    · split at hd
      · next same _ =>
        cases hd
        obtain ⟨d, was, eq⟩ := kept
        exact h6 p i d was lo hi (eq.trans unsafe_)
      · cases hd
    · exact h6 p j d hd a b unsafe_
  · intro j d hd
    simp only [List.getElem?_set] at hd
    split at hd
    · split at hd
      · cases hd; exact o
      · cases hd
    · exact h7 j d hd

theorem good_after (s : State) (h : Shape s) (n : 0 < s.calls.length) (st : s.started = true)
    (fin : s.finished = false) : Good (afterDone s).1 := by
  unfold afterDone
  split
  · next all => exact good_next s h n st fin ((batch_done s).mp all)
  · next some_open =>
    refine ⟨n, fun _ => h, by simp [st], fun _ _ => ?_, by simp [fin]⟩
    have := (not_congr (batch_done s)).mp some_open
    simp only [Classical.not_forall] at this
    obtain ⟨i, c, lo, hi, hc, d⟩ := this
    exact ⟨i, c, lo, hi, hc, d⟩

/-- Every reachable reply keeps `Good`, for every number of calls. -/
theorem good_step (s : State) (e : Event) (h : Good s) : Good (step s e).1 := by
  unfold step
  split
  · exact h
  · next fin =>
    have fin : s.finished = false := by simpa using fin
    have sh := h.shape fin
    split
    · split
      · exact h
      · next st =>
        have hi0 := h.unstarted (by simpa using st) fin
        refine good_next { s with started := true } ?_ h.calls rfl fin ?_
        · exact ⟨sh.low, sh.high, sh.before, sh.inside, sh.after, sh.alone, sh.outcome⟩
        · intro i c _ hi; simp at hi; omega
    · next i allowed =>
      split
      · exact h
      · next c hc =>
        split
        · exact h
        · next p =>
          have p : c.phase = .permitting := by simpa using p
          obtain ⟨lo, hi, st⟩ := open_in_batch s h fin i c hc (by simp [p]) (by simp [p])
          have none : c.outcome = .none := by
            have := sh.outcome i c hc; simp [p] at this; exact this
          split
          · refine ⟨by simpa using h.calls, fun _ => ?_, by simp [st], fun _ _ => ?_, by simp [fin]⟩
            · exact shape_set s sh i _ lo hi (by simp) (by simp [none]) ⟨c, hc, rfl⟩
            · refine ⟨i, { c with phase := .running }, lo, hi, ?_, by simp⟩
              have := (List.getElem?_eq_some_iff.mp hc).1
              simp [this]
          · exact good_after _ (shape_set s sh i _ lo hi (by simp) (by simp) ⟨c, hc, rfl⟩) (by simpa using h.calls)
              st fin
    · next i ok =>
      split
      · exact h
      · next c hc =>
        split
        · exact h
        · next p =>
          have p : c.phase = .running := by simpa using p
          obtain ⟨lo, hi, st⟩ := open_in_batch s h fin i c hc (by simp [p]) (by simp [p])
          refine good_after _ (shape_set s sh i _ lo hi (by simp) ?_ ⟨c, hc, rfl⟩) (by simpa using h.calls) st fin
          cases ok <;> simp
    · refine ⟨by simpa using h.calls, by simp, by simp, by simp, fun _ i c hc => ?_⟩
      simp only [List.getElem?_map, Option.map_eq_some_iff] at hc
      obtain ⟨c', hc', rfl⟩ := hc
      unfold interrupt
      split
      · next d => exact ⟨d, (sh.outcome i c' hc').mpr d⟩
      · simp

theorem good_run (es : List Event) (s : State) (h : Good s) : Good (run s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (good_step s e h)

/-! ## What one event does to one call -/

/-- Whether a step's plan asks for call `i`'s permit. -/
def asks (r : State × Plan) (i : Nat) : Bool :=
  decide (r.2.lo ≤ i ∧ i < r.2.hi) && (r.1.calls[i]?.map (·.phase) == some .permitting)

/-- Whether a step's plan runs call `i`: as the call that its permit allowed, or with its batch. -/
def runs (r : State × Plan) (i : Nat) : Bool :=
  r.2.run == some i ||
    (decide (r.2.lo ≤ i ∧ i < r.2.hi) && (r.1.calls[i]?.map (·.phase) == some .running))

/-- Every way one event may change one call, with whether its plan asks and runs. -/
inductive Move (e : Event) (i : Nat) (c : Call) : Call → Bool → Bool → Prop where
  | stay : Move e i c c false false
  | ask : c.phase = .waiting → c.gated = true →
    Move e i c { c with phase := .permitting } true false
  | begin : c.phase = .waiting → c.gated = false →
    Move e i c { c with phase := .running } false true
  | allow : c.phase = .permitting → e = .permitted i true →
    Move e i c { c with phase := .running } false true
  | deny : c.phase = .permitting → e = .permitted i false →
    Move e i c { c with phase := .done, outcome := .denied } false false
  | report : (ok : Bool) → c.phase = .running → e = .ran i ok →
    Move e i c { c with phase := .done, outcome := if ok then .ok else .failed } false false
  | cut : c.phase ≠ .done → e = .cancel →
    Move e i c { c with phase := .done, outcome := .interrupted } false false

/-- The next batch admits a waiting call, and changes no other. -/
theorem move_next (s : State) (h : Shape s) (e : Event) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) :
    ∃ c', (nextBatch s).1.calls[i]? = some c' ∧
      Move e i c c' (asks (nextBatch s) i) (runs (nextBatch s) i) := by
  unfold nextBatch
  split
  · refine ⟨c, hc, ?_⟩
    simp [asks, runs]
    exact .stay
  · generalize nextEnd s = new
    by_cases inside : s.hi ≤ i ∧ i < new
    · refine ⟨admit c, by simp [hc, inside], ?_⟩
      have w := h.after i c hc inside.1
      have g : c.gated = true ∨ c.gated = false := by cases c.gated <;> simp
      rcases g with g | g
      · have asked : admit c = { c with phase := .permitting } := by simp [admit, g]
        simpa [asks, runs, hc, inside, asked] using .ask w g
      · have ran : admit c = { c with phase := .running } := by simp [admit, g]
        simpa [asks, runs, hc, inside, ran] using .begin w g
    · refine ⟨c, by simp [hc, inside], ?_⟩
      simp [asks, runs, inside]
      exact .stay

/-- A plan that starts nothing asks nothing and runs only its permitted call. -/
theorem quiet (s : State) (i : Nat) : asks (s, {}) i = false ∧ runs (s, {}) i = false := by
  simp [asks, runs]

/-- Settling call `j` changes that call, and then as `move_next` says. -/
theorem move_settle (s : State) (h : Good s) (fin : s.finished = false) (e : Event) (j : Nat)
    (d : Call) (outcome : Outcome) (hd : s.calls[j]? = some d) (w : d.phase ≠ .waiting)
    (nd : d.phase ≠ .done) (no : outcome ≠ .none)
    (mv : Move e j d { d with phase := .done, outcome } false false) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) :
    ∃ c', (settle s j d outcome).1.calls[i]? = some c' ∧
      Move e i c c' (asks (settle s j d outcome) i) (runs (settle s j d outcome) i) := by
  obtain ⟨lo, hi, _⟩ := open_in_batch s h fin j d hd w nd
  have len := (List.getElem?_eq_some_iff.mp hd).1
  have sh := shape_set s (h.shape fin) j { d with phase := .done, outcome } lo hi (by simp)
    (by simp [no]) ⟨d, hd, rfl⟩
  unfold settle afterDone
  by_cases same : j = i
  · subst same
    rw [hd] at hc
    cases hc
    have at_ : ({ s with calls := s.calls.set j { d with phase := .done, outcome } } : State).calls[j]?
        = some { d with phase := .done, outcome } := by simp [len]
    split
    · obtain ⟨c', h1, h2⟩ := move_next _ sh e j _ at_
      -- A done call only stays, so the call's one change is the settling itself.
      generalize asks (nextBatch { s with calls := s.calls.set j { d with phase := .done, outcome } }) j = a at h2 ⊢
      generalize runs (nextBatch { s with calls := s.calls.set j { d with phase := .done, outcome } }) j = r at h2 ⊢
      cases h2 <;> simp_all
    · exact ⟨_, at_, by simpa [quiet] using mv⟩
  · have at_ : ({ s with calls := s.calls.set j { d with phase := .done, outcome } } : State).calls[i]?
        = some c := by simp [same, hc]
    split
    · exact move_next _ sh e i c at_
    · exact ⟨c, at_, by simpa [quiet] using .stay⟩

/-- Every event moves every call along one edge of the state machine in the chapter. -/
theorem moves (s : State) (h : Good s) (e : Event) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) :
    ∃ c', (step s e).1.calls[i]? = some c' ∧ Move e i c c' (asks (step s e) i) (runs (step s e) i) := by
  have still : ∃ c', (s, ({} : Plan)).1.calls[i]? = some c' ∧
      Move e i c c' (asks (s, {}) i) (runs (s, {}) i) := ⟨c, hc, by simpa [quiet] using .stay⟩
  unfold step
  split
  · exact still
  · next fin =>
    have fin : s.finished = false := by simpa using fin
    have sh := h.shape fin
    split
    · split
      · exact still
      · exact move_next { s with started := true }
          ⟨sh.low, sh.high, sh.before, sh.inside, sh.after, sh.alone, sh.outcome⟩ .start i c hc
    · next j allowed =>
      split
      · exact still
      · next d hd =>
        split
        · exact still
        · next p =>
          have p : d.phase = .permitting := by simpa using p
          split
          · next yes =>
            subst yes
            have len := (List.getElem?_eq_some_iff.mp hd).1
            by_cases same : j = i
            · subst same
              rw [hd] at hc
              cases hc
              refine ⟨{ c with phase := .running }, by simp [len], ?_⟩
              simp [asks, runs]
              exact .allow p rfl
            · refine ⟨c, by simp [same, hc], ?_⟩
              have other : (j == i) = false := by simpa using same
              simpa [asks, runs, other] using .stay
          · next no =>
            have no : allowed = false := by simpa using no
            subst no
            exact move_settle s h fin _ j d .denied hd (by simp [p]) (by simp [p]) (by simp)
              (.deny p rfl) i c hc
    · next j ok =>
      split
      · exact still
      · next d hd =>
        split
        · exact still
        · next p =>
          have p : d.phase = .running := by simpa using p
          exact move_settle s h fin _ j d _ hd (by simp [p]) (by simp [p]) (by cases ok <;> simp)
            (.report ok p rfl) i c hc
    · refine ⟨interrupt c, by simp [hc], ?_⟩
      simp [asks, runs, interrupt]
      split
      · exact .stay
      · next d => exact .cut d rfl

/-! ## The laws of a call -/

/-- T3: a gated call runs only on the answer that allows it, while it waits for that answer. -/
theorem runs_after_permit (s : State) (h : Good s) (e : Event) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) (gated : c.gated = true) (r : runs (step s e) i = true) :
    c.phase = .permitting ∧ e = .permitted i true := by
  obtain ⟨c', _, m⟩ := moves s h e i c hc
  rw [r] at m
  generalize asks (step s e) i = a at m
  cases m <;> simp_all

/-- The permits that `es` asks for call `i`, from `s`. -/
def permits (s : State) (i : Nat) : List Event → Nat
  | [] => 0
  | e :: es => (if asks (step s e) i then 1 else 0) + permits (step s e).1 i es

/-- The times that `es` runs call `i`, from `s`. -/
def dispatches (s : State) (i : Nat) : List Event → Nat
  | [] => 0
  | e :: es => (if runs (step s e) i then 1 else 0) + dispatches (step s e).1 i es

def permitsLeft (c : Call) : Nat := if c.phase = .waiting then 1 else 0

def runsLeft (c : Call) : Nat := if c.phase = .waiting ∨ c.phase = .permitting then 1 else 0

theorem counts (es : List Event) (s : State) (h : Good s) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) :
    permits s i es ≤ permitsLeft c ∧ dispatches s i es ≤ runsLeft c := by
  induction es generalizing s c with
  | nil => simp [permits, dispatches]
  | cons e es ih =>
    obtain ⟨c', hc', m⟩ := moves s h e i c hc
    have rest := ih _ (good_step s e h) c' hc'
    unfold permits dispatches
    generalize asks (step s e) i = a at m ⊢
    generalize runs (step s e) i = r at m ⊢
    cases m <;> simp_all [permitsLeft, runsLeft] <;> omega

theorem calls_length (s : State) (e : Event) :
    (step s e).1.calls.length = s.calls.length := by
  unfold step settle afterDone nextBatch
  repeat' split
  all_goals simp_all

/-- An answer for a call that the reply does not hold asks nothing and runs nothing. -/
theorem no_call (es : List Event) (s : State) (i : Nat) (h : s.calls[i]? = none) :
    permits s i es = 0 ∧ dispatches s i es = 0 := by
  induction es generalizing s with
  | nil => exact ⟨rfl, rfl⟩
  | cons e es ih =>
    have next : (step s e).1.calls[i]? = none := by
      rw [List.getElem?_eq_none_iff] at h ⊢
      rw [calls_length]; exact h
    have rest := ih _ next
    have quiet : (step s e).2.run ≠ some i := by
      revert h
      unfold step settle afterDone nextBatch
      repeat' split
      all_goals simp_all
      all_goals (intro h eq; subst eq; simp_all)
    simp [permits, dispatches, asks, runs, next, rest, quiet]

/-- T4: whatever the host answers, late, twice or for another call, each call gets at most one
permit and runs at most once. -/
theorem at_most_once (es : List Event) (s : State) (h : Good s) (i : Nat) :
    permits s i es ≤ 1 ∧ dispatches s i es ≤ 1 := by
  cases hc : s.calls[i]? with
  | some c =>
    have := counts es s h i c hc
    unfold permitsLeft runsLeft at this
    constructor
    · exact Nat.le_trans this.1 (by split <;> omega)
    · exact Nat.le_trans this.2 (by split <;> omega)
  | none =>
    have := no_call es s i hc
    omega

/-- One outcome per call: a call that is done never changes again. -/
theorem outcome_stays (es : List Event) (s : State) (h : Good s) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) (d : c.phase = .done) : (run s es).calls[i]? = some c := by
  induction es generalizing s with
  | nil => exact hc
  | cons e es ih =>
    obtain ⟨c', hc', m⟩ := moves s h e i c hc
    have same : c' = c := by
      generalize asks (step s e) i = a at m
      generalize runs (step s e) i = r at m
      cases m <;> simp_all
    exact ih _ (good_step s e h) (same ▸ hc')

/-! ## The laws of a reply -/

/-- T1: when a plan starts calls, every call before them is done. -/
theorem batches_in_order (s : State) (h : Good s) (e : Event)
    (starts : (step s e).2.lo < (step s e).2.hi) (i : Nat) (c : Call)
    (hc : (step s e).1.calls[i]? = some c) (before : i < (step s e).2.lo) : c.phase = .done := by
  have g := good_step s e h
  have batch : (step s e).2.lo = (step s e).1.lo ∧ (step s e).1.finished = false := by
    revert starts
    unfold step settle afterDone nextBatch
    repeat' split
    all_goals simp_all
  exact (g.shape batch.2).before i c hc (batch.1 ▸ before)

/-- T2: with `parallel` off, an open call that is not safe is alone. -/
theorem runs_alone (s : State) (h : Good s) (off : s.parallel = false) (fin : s.finished = false)
    (i j : Nat) (c d : Call) (hc : s.calls[i]? = some c) (hd : s.calls[j]? = some d)
    (acts : c.safe = false)
    (ci : c.phase ≠ .waiting ∧ c.phase ≠ .done) (dj : d.phase ≠ .waiting ∧ d.phase ≠ .done) :
    i = j := by
  have a := open_in_batch s h fin i c hc ci.1 ci.2
  have b := open_in_batch s h fin j d hd dj.1 dj.2
  have := (h.shape fin).alone off i c hc a.1 a.2.1 acts
  omega

/-- T5: a cancel starts nothing, ends every open call as interrupted, and changes no done one. -/
theorem cancel_interrupts (s : State) (h : Good s) (fin : s.finished = false) (i : Nat) (c : Call)
    (hc : s.calls[i]? = some c) :
    (step s .cancel).2 = { finished := true } ∧
      (step s .cancel).1.calls[i]? =
        some (if c.phase = .done then c else { c with phase := .done, outcome := .interrupted }) := by
  have _ := h
  simp [step, fin, hc, interrupt]

/-- T5, T6: a finished reply changes nothing, starts nothing, and never finishes again. -/
theorem finished_is_quiet (es : List Event) (s : State) (fin : s.finished = true) :
    run s es = s ∧ ∀ e, step s e = (s, {}) := by
  have one : ∀ e, step s e = (s, {}) := by intro e; simp [step, fin]
  refine ⟨?_, one⟩
  induction es with
  | nil => rfl
  | cons e es ih => simp [run, one, ih]

/-- T6: the plan that finishes the reply comes with every call done, and with an outcome for the
result of each. -/
theorem finishes_when_done (s : State) (h : Good s) (e : Event)
    (fin : (step s e).2.finished = true) (i : Nat) (c : Call)
    (hc : (step s e).1.calls[i]? = some c) : c.phase = .done ∧ c.outcome ≠ .none := by
  have ended : (step s e).1.finished = true := by
    revert fin
    unfold step settle afterDone nextBatch
    repeat' split
    all_goals simp_all
  exact (good_step s e h).ended ended i c hc

/-- The plans of `es` that finish the reply, from `s`. -/
def finishes (s : State) : List Event → Nat
  | [] => 0
  | e :: es => (if (step s e).2.finished then 1 else 0) + finishes (step s e).1 es

theorem finishes_once (es : List Event) (s : State) :
    finishes s es + (if s.finished then 1 else 0) ≤ 1 := by
  induction es generalizing s with
  | nil => simp [finishes]; split <;> omega
  | cons e es ih =>
    have rest := ih (step s e).1
    have marks : (step s e).2.finished = true → (step s e).1.finished = true := by
      unfold step settle afterDone nextBatch
      repeat' split
      all_goals simp_all
    unfold finishes
    cases f : s.finished
    · cases p : (step s e).2.finished
      · simp
        split at rest <;> omega
      · simp [marks p] at rest
        simp [rest]
    · have still := (finished_is_quiet [] s f).2 e
      simp [still, f] at rest ⊢
      exact rest

/-! ## Rank: how many events a reply can still accept -/

/-- The answers that a call still takes: a permit and a report, or a report. -/
def weight (c : Call) : Nat :=
  match c.phase with
  | .waiting | .permitting => 2
  | .running => 1
  | .done => 0

def total (calls : List Call) : Nat := (calls.map weight).sum

def rank (s : State) : Nat := (if s.started then 0 else 1) + total s.calls

theorem total_set (l : List Call) (i : Nat) (c d : Call) (hc : l[i]? = some c) :
    total (l.set i d) + weight c = total l + weight d := by
  induction l generalizing i with
  | nil => simp at hc
  | cons x xs ih =>
    cases i with
    | zero => simp at hc; subst hc; simp [total]; omega
    | succ i =>
      have := ih i (by simpa using hc)
      simp [total] at this ⊢; omega

/-- A map that raises no call's weight raises no total. -/
theorem total_mapIdx (l : List Call) (f : Nat → Call → Call)
    (h : ∀ (i : Nat) (c : Call), l[i]? = some c → weight (f i c) ≤ weight c) :
    total (l.mapIdx f) ≤ total l := by
  induction l generalizing f with
  | nil => simp [total]
  | cons x xs ih =>
    have head := h 0 x (by simp)
    have tail := ih (fun i => f (i + 1)) (fun i c hc => h (i + 1) c (by simpa using hc))
    simp only [List.mapIdx_cons, total, List.map_cons, List.sum_cons] at tail ⊢
    omega

theorem total_next (s : State) (h : Shape s) : total (nextBatch s).1.calls ≤ total s.calls := by
  unfold nextBatch
  split
  · exact Nat.le_refl _
  · generalize nextEnd s = new
    apply total_mapIdx
    intro i c hc
    split
    · next inside =>
      have w := h.after i c hc inside.1
      simp [weight, w, admit]
      cases c.gated <;> simp
    · exact Nat.le_refl _

theorem total_settle (s : State) (h : Good s) (fin : s.finished = false) (i : Nat) (c : Call)
    (outcome : Outcome) (hc : s.calls[i]? = some c) (w : c.phase ≠ .waiting)
    (d : c.phase ≠ .done) (no : outcome ≠ .none) :
    total (settle s i c outcome).1.calls < total s.calls := by
  obtain ⟨lo, hi, _⟩ := open_in_batch s h fin i c hc w d
  have sh := shape_set s (h.shape fin) i { c with phase := .done, outcome } lo hi (by simp)
    (by simp [no]) ⟨c, hc, rfl⟩
  have less : total (s.calls.set i { c with phase := .done, outcome }) < total s.calls := by
    have := total_set s.calls i c { c with phase := .done, outcome } hc
    have : 0 < weight c := by unfold weight; cases p : c.phase <;> simp_all
    simp only [weight] at *
    omega
  unfold settle afterDone
  split
  · exact Nat.lt_of_le_of_lt (total_next _ sh) less
  · exact less

theorem settle_started (s : State) (i : Nat) (c : Call) (outcome : Outcome) :
    (settle s i c outcome).1.started = s.started := by
  unfold settle afterDone nextBatch
  repeat' split
  all_goals rfl

theorem total_interrupt (l : List Call) : total (l.map interrupt) = 0 := by
  induction l with
  | nil => rfl
  | cons x xs ih =>
    have : weight (interrupt x) = 0 := by
      by_cases d : x.phase = .done <;> simp [interrupt, weight, d]
    simp [total, this] at ih ⊢
    exact ih

/-- T7: an event that changes the reply lowers the rank, whatever the host answers. -/
theorem step_lowers_rank (s : State) (e : Event) (h : Good s) (changed : (step s e).1 ≠ s) :
    rank (step s e).1 < rank s := by
  revert changed
  unfold step
  split
  · intro c; exact absurd rfl c
  · next fin =>
    have fin : s.finished = false := by simpa using fin
    split
    · split
      · intro c; exact absurd rfl c
      · next st =>
        intro _
        have sh := h.shape fin
        have less := total_next { s with started := true }
          ⟨sh.low, sh.high, sh.before, sh.inside, sh.after, sh.alone, sh.outcome⟩
        have on : (nextBatch { s with started := true }).1.started = true := by
          unfold nextBatch; split <;> rfl
        simp [rank, on, st]
        simpa using Nat.lt_of_le_of_lt less (by simp)
    · next i allowed =>
      split
      · intro c; exact absurd rfl c
      · next c hc =>
        split
        · intro c; exact absurd rfl c
        · next p =>
          have p : c.phase = .permitting := by simpa using p
          intro _
          split
          · have := total_set s.calls i c { c with phase := .running } hc
            simp [weight, p] at this
            simp [rank]
            omega
          · have := total_settle s h fin i c .denied hc (by simp [p]) (by simp [p]) (by simp)
            simp [rank, settle_started]
            omega
    · next i ok =>
      split
      · intro c; exact absurd rfl c
      · next c hc =>
        split
        · intro c; exact absurd rfl c
        · next p =>
          have p : c.phase = .running := by simpa using p
          intro _
          have := total_settle s h fin i c (if ok then .ok else .failed) hc (by simp [p])
            (by simp [p]) (by cases ok <;> simp)
          simp only [rank, settle_started]
          omega
    · intro _
      simp only [rank, total_interrupt]
      cases st : s.started
      · have w := (h.shape fin).after 0 (s.calls[0]'h.calls)
          (List.getElem?_eq_getElem h.calls) (by simp [h.unstarted st fin])
        have := total_set s.calls 0 _ { s.calls[0]'h.calls with phase := .done }
          (List.getElem?_eq_getElem h.calls)
        simp [weight, w] at this
        simp
        omega
      · obtain ⟨i, c, _, _, hc, d⟩ := h.active st fin
        have := total_set s.calls i c { c with phase := .done } hc
        have : 0 < weight c := by unfold weight; cases p : c.phase <;> simp_all
        simp only [weight] at *
        simp
        omega

/-- The events in `es` that change the reply, from `s`: the ones it accepts. -/
def accepted (s : State) : List Event → Nat
  | [] => 0
  | e :: es => (if (step s e).1 = s then 0 else 1) + accepted (step s e).1 es

theorem accepted_le_rank (es : List Event) (s : State) (h : Good s) :
    accepted s es ≤ rank s := by
  induction es generalizing s with
  | nil => simp [accepted]
  | cons e es ih =>
    have rest := ih _ (good_step s e h)
    unfold accepted
    split
    · next same => rw [same] at rest ⊢; omega
    · next changed => have := step_lowers_rank s e h changed; omega

/-- T7: a reply with `n` calls accepts at most `1 + 2 * n` events, however many the host sends. -/
theorem accepted_bounded (es : List Event) (s : State) (h : Fresh s) :
    accepted s es ≤ 1 + 2 * s.calls.length := by
  have bound := accepted_le_rank es s (good_fresh s h)
  have most : ∀ l : List Call, total l ≤ 2 * l.length := by
    intro l
    induction l with
    | nil => simp [total]
    | cons x xs ih =>
      have : weight x ≤ 2 := by unfold weight; split <;> omega
      simp [total] at ih ⊢; omega
  have := most s.calls
  simp [rank, h.2.1] at bound
  omega

/-- The answers the host owes: the start, and one for each open call. A cancel is no answer. -/
def Owed (s : State) (e : Event) : Prop :=
  match e with
  | .start => s.started = false
  | .permitted i _ => ∃ c : Call, s.calls[i]? = some c ∧ c.phase = .permitting
  | .ran i _ => ∃ c : Call, s.calls[i]? = some c ∧ c.phase = .running
  | .cancel => False

/-- T7: an unfinished reply always waits for an answer. -/
theorem owes_answer (s : State) (h : Good s) (fin : s.finished = false) : ∃ e, Owed s e := by
  cases st : s.started
  · exact ⟨.start, st⟩
  · obtain ⟨i, c, lo, hi, hc, d⟩ := h.active st fin
    have w := (h.shape fin).inside i c hc lo hi
    cases p : c.phase
    · exact absurd p w
    · exact ⟨.permitted i true, c, hc, p⟩
    · exact ⟨.ran i true, c, hc, p⟩
    · exact absurd p d

/-- T7: each answer owed changes the reply. With `accepted_bounded`, a reply whose host keeps
answering finishes. -/
theorem answer_moves (s : State) (h : Good s) (fin : s.finished = false) (e : Event)
    (owed : Owed s e) : (step s e).1 ≠ s := by
  intro same
  cases e with
  | start =>
    have st : s.started = false := owed
    have : (step s .start).1.started = true := by
      simp only [step, fin, st]
      simp only [Bool.false_eq_true, ite_false]
      unfold nextBatch
      split <;> rfl
    rw [same, st] at this
    cases this
  | permitted i allowed =>
    obtain ⟨c, hc, p⟩ := owed
    cases allowed
    · have less := total_settle s h fin i c .denied hc (by simp [p]) (by simp [p]) (by simp)
      have : (step s (.permitted i false)).1 = (settle s i c .denied).1 := by
        simp [step, fin, hc, p]
      rw [← this, same] at less
      omega
    · have eq : (step s (.permitted i true)).1 =
          { s with calls := s.calls.set i { c with phase := .running } } := by
        simp [step, fin, hc, p]
      have less := total_set s.calls i c { c with phase := .running } hc
      have := congrArg (fun t : State => total t.calls) (eq.symm.trans same)
      simp [weight, p] at less
      simp at this
      omega
  | ran i ok =>
    obtain ⟨c, hc, p⟩ := owed
    have less := total_settle s h fin i c (if ok then .ok else .failed) hc (by simp [p])
      (by simp [p]) (by cases ok <;> simp)
    have : (step s (.ran i ok)).1 = (settle s i c (if ok then .ok else .failed)).1 := by
      simp [step, fin, hc, p]
    rw [← this, same] at less
    omega
  | cancel => exact owed

/-! ## The executable model

`lean --run Tools.lean CASES` reads one case per line: the batching, the calls and the events. It
prints the plan and every call after each event, and `tests/labs/tools_model_lab.zig` compares
them with the Zig core's. -/

def bit (b : Bool) : String := if b then "1" else "0"

/-- `start`, `cancel`, or a letter and an index: `a` allows, `d` denies, `o` is ok, `f` failed. -/
def parseEvent (t : String) : Option Event :=
  match t with
  | "start" => some .start
  | "cancel" => some .cancel
  | _ =>
    match (t.drop 1).toNat?, t.front with
    | some i, 'a' => some (.permitted i true)
    | some i, 'd' => some (.permitted i false)
    | some i, 'o' => some (.ran i true)
    | some i, 'f' => some (.ran i false)
    | _, _ => none

def renderCall (c : Call) : String :=
  let phase := match c.phase with
    | .waiting => "w" | .permitting => "p" | .running => "r" | .done => "d"
  let outcome := match c.outcome with
    | .none => "-" | .ok => "o" | .failed => "f" | .denied => "d" | .interrupted => "i"
  phase ++ outcome

def render (s : State) (p : Plan) : String :=
  let calls := String.join (s.calls.map renderCall)
  let allowed := match p.run with | some i => toString i | none => "-"
  let flags := bit s.started ++ bit s.cancelled ++ bit s.finished ++ bit p.finished
  s!"{calls},{s.lo},{s.hi},{p.lo},{p.hi},{allowed},{flags}"

/-- A case is `P KINDS EVENT...`: `P` is 1 for one batch. `KINDS` has a digit for each call, 1 if it is
gated plus 2 if it is safe. -/
def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some parallel := tokens[0]? | return ""
  let some kinds := tokens[1]? | return "bad kinds"
  let calls := kinds.toList.map fun k =>
    ({ gated := k == '1' || k == '3', safe := k == '2' || k == '3' } : Call)
  let mut s : State := { calls, parallel := parallel == "1" }
  let mut out := ""
  for token in tokens.drop 2 do
    let some event := parseEvent token | return s!"bad event {token}"
    let (next, plan) := step s event
    s := next
    out := out ++ render s plan ++ " "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Tools.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
